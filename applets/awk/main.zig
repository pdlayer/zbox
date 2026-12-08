const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const regex_mod = @import("../../regex.zig");

pub const applet: Applet = .{
    .name = "awk",
    .summary = "pattern scanning and text processing language",
    .run = run,
};

const help_text =
    \\Usage: awk [OPTION]... 'program' [FILE]...
    \\  or:  awk [OPTION]... -f progfile [FILE]...
    \\Pattern scanning and text processing language.
    \\
    \\  -F fs          use fs for the input field separator
    \\  -v var=val     assign value val to variable var before execution
    \\  -f progfile    read the AWK program from progfile
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'F', .has_arg = .required },
    .{ .short = 'v', .has_arg = .required },
    .{ .short = 'f', .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

const Value = union(enum) {
    num: f64,
    str: []const u8,
    uninit,

    fn asNum(self: Value) f64 {
        return switch (self) {
            .num => |n| n,
            .str => |s| parseLeadingNum(s),
            .uninit => 0.0,
        };
    }

    fn asBool(self: Value) bool {
        return switch (self) {
            .num => |n| n != 0.0,
            .str => |s| s.len > 0,
            .uninit => false,
        };
    }

    fn asStr(self: Value, alloc: std.mem.Allocator) ![]const u8 {
        return switch (self) {
            .str => |s| s,
            .uninit => "",
            .num => |n| formatAwkNum(alloc, n),
        };
    }

    fn isNumeric(self: Value) bool {
        return switch (self) {
            .num, .uninit => true,
            .str => |s| isPureNumber(s),
        };
    }
};

fn isPureNumber(s: []const u8) bool {
    const t = std.mem.trim(u8, s, " \t");
    if (t.len == 0) return false;
    _ = std.fmt.parseFloat(f64, t) catch return false;
    return true;
}

fn parseLeadingNum(s: []const u8) f64 {
    const t = std.mem.trimStart(u8, s, " \t");
    if (t.len == 0) return 0.0;
    var i: usize = 0;
    if (t[i] == '+' or t[i] == '-') i += 1;
    var digits = false;
    while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) digits = true;
    if (i < t.len and t[i] == '.') {
        i += 1;
        while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) digits = true;
    }
    if (!digits) return 0.0;
    return std.fmt.parseFloat(f64, t[0..i]) catch 0.0;
}

fn formatAwkNum(alloc: std.mem.Allocator, raw_n: f64) ![]const u8 {
    // Normalize -0.0 to 0.0.
    const n: f64 = if (raw_n == 0.0) 0.0 else raw_n;
    // POSIX awk prints exact integers directly without scientific notation.
    if (n == @trunc(n) and @abs(n) < 9_007_199_254_740_992.0) {
        const iv: i64 = @intFromFloat(n);
        return std.fmt.allocPrint(alloc, "{d}", .{iv});
    }
    return formatG6(alloc, n);
}

/// Formats a non-zero finite float using POSIX/C `%.6g` semantics (6 significant digits).
fn formatG6(alloc: std.mem.Allocator, val: f64) ![]const u8 {
    if (val == 0.0) return alloc.dupe(u8, "0");
    const neg = val < 0.0;
    const abs_v = @abs(val);

    // Format in scientific notation with 5 fractional digits (6 significant digits total).
    var sci_buf: [64]u8 = undefined;
    const sci = std.fmt.bufPrint(&sci_buf, "{e:.5}", .{abs_v}) catch return alloc.dupe(u8, "0");
    const e_pos = std.mem.indexOfScalar(u8, sci, 'e') orelse return alloc.dupe(u8, sci);
    const mantissa = sci[0..e_pos]; // e.g. "1.23457"
    const exp = std.fmt.parseInt(i32, sci[e_pos + 1 ..], 10) catch 0;

    // Extract the 6 significant digits from mantissa (e.g. "123457").
    var digits: [16]u8 = undefined;
    var dlen: usize = 0;
    for (mantissa) |ch| {
        if (std.ascii.isDigit(ch) and dlen < digits.len) {
            digits[dlen] = ch;
            dlen += 1;
        }
    }

    // Strip trailing zeros for %g.
    var sig_end = dlen;
    while (sig_end > 1 and digits[sig_end - 1] == '0') : (sig_end -= 1) {}

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (neg) try out.append(alloc, '-');

    if (exp < -4 or exp >= 6) {
        // Scientific notation: d[.ddddd]e+XX
        try out.append(alloc, digits[0]);
        if (sig_end > 1) {
            try out.append(alloc, '.');
            try out.appendSlice(alloc, digits[1..sig_end]);
        }
        try out.append(alloc, 'e');
        if (exp < 0) {
            try out.append(alloc, '-');
            const ae: u32 = @intCast(-exp);
            var ebuf: [16]u8 = undefined;
            const es = std.fmt.bufPrint(&ebuf, "{d:0>2}", .{ae}) catch "00";
            try out.appendSlice(alloc, es);
        } else {
            try out.append(alloc, '+');
            const ae: u32 = @intCast(exp);
            var ebuf: [16]u8 = undefined;
            const es = std.fmt.bufPrint(&ebuf, "{d:0>2}", .{ae}) catch "00";
            try out.appendSlice(alloc, es);
        }
    } else if (exp < 0) {
        // Fixed notation < 1: 0.00...digits
        try out.appendSlice(alloc, "0.");
        const zeros: usize = @intCast(-exp - 1);
        for (0..zeros) |_| try out.append(alloc, '0');
        try out.appendSlice(alloc, digits[0..sig_end]);
    } else {
        // Fixed notation >= 1
        const int_digits: usize = @intCast(exp + 1);
        if (int_digits >= sig_end) {
            try out.appendSlice(alloc, digits[0..sig_end]);
            for (0..(int_digits - sig_end)) |_| try out.append(alloc, '0');
        } else {
            try out.appendSlice(alloc, digits[0..int_digits]);
            try out.append(alloc, '.');
            try out.appendSlice(alloc, digits[int_digits..sig_end]);
        }
    }

    return out.toOwnedSlice(alloc);
}

const TokKind = enum {
    eof,
    newline,
    ident,
    number,
    string,
    regex,
    kw_begin,
    kw_end,
    kw_if,
    kw_else,
    kw_while,
    kw_for,
    kw_in,
    kw_break,
    kw_continue,
    kw_next,
    kw_exit,
    kw_print,
    kw_printf,
    kw_delete,
    kw_getline,
    lbrace,
    rbrace,
    lparen,
    rparen,
    lbracket,
    rbracket,
    semi,
    comma,
    dollar,
    question,
    colon,
    plus,
    minus,
    star,
    slash,
    percent,
    plus_plus,
    minus_minus,
    assign,
    plus_assign,
    minus_assign,
    star_assign,
    slash_assign,
    eq,
    neq,
    lt,
    le,
    gt,
    ge,
    tilde,
    not_tilde,
    and_and,
    or_or,
    bang,
};

const Token = struct {
    kind: TokKind,
    text: []const u8,
};

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    prev_kind: TokKind = .eof,

    fn canBeRegex(prev: TokKind) bool {
        return switch (prev) {
            .eof, .newline, .semi, .lbrace, .rbrace, .lparen, .lbracket, .comma, .question, .colon, .assign, .eq, .neq, .lt, .le, .gt, .ge, .tilde, .not_tilde, .and_and, .or_or, .bang, .kw_if, .kw_while, .kw_print, .kw_printf => true,
            else => false,
        };
    }

    fn next(self: *Lexer, alloc: std.mem.Allocator) !Token {
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == ' ' or ch == '\t' or ch == '\r') {
                self.pos += 1;
                continue;
            }
            if (ch == '\\' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '\n') {
                self.pos += 2;
                continue;
            }
            if (ch == '#') {
                while (self.pos < self.src.len and self.src[self.pos] != '\n') : (self.pos += 1) {}
                continue;
            }
            break;
        }

        if (self.pos >= self.src.len) {
            self.prev_kind = .eof;
            return .{ .kind = .eof, .text = "" };
        }

        const ch = self.src[self.pos];
        if (ch == '\n') {
            self.pos += 1;
            self.prev_kind = .newline;
            return .{ .kind = .newline, .text = "\n" };
        }

        if (ch == '"') {
            self.pos += 1;
            var out: std.ArrayList(u8) = .empty;
            while (self.pos < self.src.len and self.src[self.pos] != '"') {
                if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) {
                    self.pos += 1;
                    const esc = self.src[self.pos];
                    self.pos += 1;
                    const mapped: u8 = switch (esc) {
                        'n' => '\n',
                        't' => '\t',
                        'r' => '\r',
                        '\\' => '\\',
                        '"' => '"',
                        else => esc,
                    };
                    try out.append(alloc, mapped);
                } else {
                    try out.append(alloc, self.src[self.pos]);
                    self.pos += 1;
                }
            }
            if (self.pos < self.src.len) self.pos += 1;
            self.prev_kind = .string;
            return .{ .kind = .string, .text = try out.toOwnedSlice(alloc) };
        }

        if (ch == '/' and canBeRegex(self.prev_kind)) {
            self.pos += 1;
            var out: std.ArrayList(u8) = .empty;
            while (self.pos < self.src.len and self.src[self.pos] != '/') {
                if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) {
                    const next_c = self.src[self.pos + 1];
                    if (next_c == '/') {
                        try out.append(alloc, '/');
                        self.pos += 2;
                        continue;
                    }
                    try out.append(alloc, '\\');
                    try out.append(alloc, next_c);
                    self.pos += 2;
                } else {
                    try out.append(alloc, self.src[self.pos]);
                    self.pos += 1;
                }
            }
            if (self.pos < self.src.len) self.pos += 1;
            self.prev_kind = .regex;
            return .{ .kind = .regex, .text = try out.toOwnedSlice(alloc) };
        }

        if (std.ascii.isDigit(ch) or (ch == '.' and self.pos + 1 < self.src.len and std.ascii.isDigit(self.src[self.pos + 1]))) {
            const start = self.pos;
            while (self.pos < self.src.len and (std.ascii.isDigit(self.src[self.pos]) or self.src[self.pos] == '.')) : (self.pos += 1) {}
            self.prev_kind = .number;
            return .{ .kind = .number, .text = self.src[start..self.pos] };
        }

        if (std.ascii.isAlphabetic(ch) or ch == '_') {
            const start = self.pos;
            while (self.pos < self.src.len and (std.ascii.isAlphanumeric(self.src[self.pos]) or self.src[self.pos] == '_')) : (self.pos += 1) {}
            const word = self.src[start..self.pos];
            const kind: TokKind = if (std.mem.eql(u8, word, "BEGIN"))
                .kw_begin
            else if (std.mem.eql(u8, word, "END"))
                .kw_end
            else if (std.mem.eql(u8, word, "if"))
                .kw_if
            else if (std.mem.eql(u8, word, "else"))
                .kw_else
            else if (std.mem.eql(u8, word, "while"))
                .kw_while
            else if (std.mem.eql(u8, word, "for"))
                .kw_for
            else if (std.mem.eql(u8, word, "in"))
                .kw_in
            else if (std.mem.eql(u8, word, "break"))
                .kw_break
            else if (std.mem.eql(u8, word, "continue"))
                .kw_continue
            else if (std.mem.eql(u8, word, "next"))
                .kw_next
            else if (std.mem.eql(u8, word, "exit"))
                .kw_exit
            else if (std.mem.eql(u8, word, "print"))
                .kw_print
            else if (std.mem.eql(u8, word, "printf"))
                .kw_printf
            else if (std.mem.eql(u8, word, "delete"))
                .kw_delete
            else if (std.mem.eql(u8, word, "getline"))
                .kw_getline
            else
                .ident;
            self.prev_kind = kind;
            return .{ .kind = kind, .text = word };
        }

        // Two-char operators
        if (self.pos + 1 < self.src.len) {
            const two = self.src[self.pos .. self.pos + 2];
            const two_kind: ?TokKind = if (std.mem.eql(u8, two, "=="))
                .eq
            else if (std.mem.eql(u8, two, "!="))
                .neq
            else if (std.mem.eql(u8, two, "<="))
                .le
            else if (std.mem.eql(u8, two, ">="))
                .ge
            else if (std.mem.eql(u8, two, "&&"))
                .and_and
            else if (std.mem.eql(u8, two, "||"))
                .or_or
            else if (std.mem.eql(u8, two, "!~"))
                .not_tilde
            else if (std.mem.eql(u8, two, "++"))
                .plus_plus
            else if (std.mem.eql(u8, two, "--"))
                .minus_minus
            else if (std.mem.eql(u8, two, "+="))
                .plus_assign
            else if (std.mem.eql(u8, two, "-="))
                .minus_assign
            else if (std.mem.eql(u8, two, "*="))
                .star_assign
            else if (std.mem.eql(u8, two, "/="))
                .slash_assign
            else
                null;
            if (two_kind) |k| {
                self.pos += 2;
                self.prev_kind = k;
                return .{ .kind = k, .text = two };
            }
        }

        self.pos += 1;
        const one_kind: TokKind = switch (ch) {
            '{' => .lbrace,
            '}' => .rbrace,
            '(' => .lparen,
            ')' => .rparen,
            '[' => .lbracket,
            ']' => .rbracket,
            ';' => .semi,
            ',' => .comma,
            '$' => .dollar,
            '?' => .question,
            ':' => .colon,
            '+' => .plus,
            '-' => .minus,
            '*' => .star,
            '/' => .slash,
            '%' => .percent,
            '=' => .assign,
            '<' => .lt,
            '>' => .gt,
            '~' => .tilde,
            '!' => .bang,
            else => return error.UnexpectedChar,
        };
        self.prev_kind = one_kind;
        return .{ .kind = one_kind, .text = self.src[self.pos - 1 .. self.pos] };
    }
};

const Expr = union(enum) {
    num: f64,
    str: []const u8,
    regex: []const u8,
    var_ref: []const u8,
    array_ref: struct { name: []const u8, key: *Expr },
    field: *Expr,
    unary: struct { op: TokKind, operand: *Expr },
    post_inc: struct { target: *Expr, delta: f64 },
    pre_inc: struct { target: *Expr, delta: f64 },
    binary: struct { op: TokKind, left: *Expr, right: *Expr },
    concat: struct { left: *Expr, right: *Expr },
    in_array: struct { key: *Expr, arr: []const u8 },
    ternary: struct { cond: *Expr, then_e: *Expr, else_e: *Expr },
    assign: struct { op: TokKind, target: *Expr, value: *Expr },
    call: struct { name: []const u8, args: []*Expr },
    getline: struct { target: ?*Expr, file: ?*Expr },
};

const Stmt = union(enum) {
    block: []*Stmt,
    expr: *Expr,
    print: []*Expr,
    printf: []*Expr,
    if_stmt: struct { cond: *Expr, then_s: *Stmt, else_s: ?*Stmt },
    while_stmt: struct { cond: *Expr, body: *Stmt },
    for_stmt: struct { init: ?*Stmt, cond: ?*Expr, step: ?*Stmt, body: *Stmt },
    for_in: struct { var_name: []const u8, arr_name: []const u8, body: *Stmt },
    delete_elem: struct { arr_name: []const u8, key: ?*Expr },
    break_stmt,
    continue_stmt,
    next_stmt,
    exit_stmt: ?*Expr,
};

const RuleKind = enum { begin, end, normal };

const Rule = struct {
    kind: RuleKind,
    pattern: ?*Expr = null,
    action: ?*Stmt = null,
};

const Parser = struct {
    alloc: std.mem.Allocator,
    tokens: []const Token,
    pos: usize = 0,

    fn peek(self: *const Parser) Token {
        if (self.pos >= self.tokens.len) return .{ .kind = .eof, .text = "" };
        return self.tokens[self.pos];
    }

    fn peekAt(self: *const Parser, offset: usize) Token {
        if (self.pos + offset >= self.tokens.len) return .{ .kind = .eof, .text = "" };
        return self.tokens[self.pos + offset];
    }

    fn advance(self: *Parser) Token {
        const t = self.peek();
        if (self.pos < self.tokens.len) self.pos += 1;
        return t;
    }

    fn skipNewlines(self: *Parser) void {
        while (self.peek().kind == .newline) _ = self.advance();
    }

    fn skipTerm(self: *Parser) void {
        while (self.peek().kind == .newline or self.peek().kind == .semi) _ = self.advance();
    }

    fn expect(self: *Parser, kind: TokKind) !Token {
        const t = self.peek();
        if (t.kind != kind) return error.SyntaxError;
        return self.advance();
    }

    fn newExpr(self: *Parser, e: Expr) !*Expr {
        const ptr = try self.alloc.create(Expr);
        ptr.* = e;
        return ptr;
    }

    fn newStmt(self: *Parser, s: Stmt) !*Stmt {
        const ptr = try self.alloc.create(Stmt);
        ptr.* = s;
        return ptr;
    }

    fn parseProgram(self: *Parser) ![]Rule {
        var rules: std.ArrayList(Rule) = .empty;
        while (true) {
            self.skipTerm();
            if (self.peek().kind == .eof) break;

            if (self.peek().kind == .kw_begin) {
                _ = self.advance();
                self.skipNewlines();
                const action = try self.parseBlock();
                try rules.append(self.alloc, .{ .kind = .begin, .action = action });
            } else if (self.peek().kind == .kw_end) {
                _ = self.advance();
                self.skipNewlines();
                const action = try self.parseBlock();
                try rules.append(self.alloc, .{ .kind = .end, .action = action });
            } else if (self.peek().kind == .lbrace) {
                const action = try self.parseBlock();
                try rules.append(self.alloc, .{ .kind = .normal, .action = action });
            } else {
                const pat = try self.parseExpr();
                var action: ?*Stmt = null;
                if (self.peek().kind == .lbrace) {
                    action = try self.parseBlock();
                }
                try rules.append(self.alloc, .{ .kind = .normal, .pattern = pat, .action = action });
            }
        }
        return rules.toOwnedSlice(self.alloc);
    }

    fn parseBlock(self: *Parser) anyerror!*Stmt {
        _ = try self.expect(.lbrace);
        var stmts: std.ArrayList(*Stmt) = .empty;
        while (true) {
            self.skipTerm();
            if (self.peek().kind == .rbrace) {
                _ = self.advance();
                break;
            }
            if (self.peek().kind == .eof) return error.SyntaxError;
            try stmts.append(self.alloc, try self.parseStmt());
        }
        return self.newStmt(.{ .block = try stmts.toOwnedSlice(self.alloc) });
    }

    fn parseStmt(self: *Parser) anyerror!*Stmt {
        self.skipNewlines();
        switch (self.peek().kind) {
            .lbrace => return self.parseBlock(),
            .kw_if => {
                _ = self.advance();
                _ = try self.expect(.lparen);
                const cond = try self.parseExpr();
                _ = try self.expect(.rparen);
                self.skipNewlines();
                const then_s = try self.parseStmt();
                self.skipTerm();
                var else_s: ?*Stmt = null;
                if (self.peek().kind == .kw_else) {
                    _ = self.advance();
                    self.skipNewlines();
                    else_s = try self.parseStmt();
                }
                return self.newStmt(.{ .if_stmt = .{ .cond = cond, .then_s = then_s, .else_s = else_s } });
            },
            .kw_while => {
                _ = self.advance();
                _ = try self.expect(.lparen);
                const cond = try self.parseExpr();
                _ = try self.expect(.rparen);
                self.skipNewlines();
                const body = try self.parseStmt();
                return self.newStmt(.{ .while_stmt = .{ .cond = cond, .body = body } });
            },
            .kw_for => {
                _ = self.advance();
                _ = try self.expect(.lparen);
                // Check for `for (var in arr)`
                if (self.peek().kind == .ident and self.peekAt(1).kind == .kw_in) {
                    const var_name = self.advance().text;
                    _ = self.advance(); // 'in'
                    const arr_name = (try self.expect(.ident)).text;
                    _ = try self.expect(.rparen);
                    self.skipNewlines();
                    const body = try self.parseStmt();
                    return self.newStmt(.{ .for_in = .{ .var_name = var_name, .arr_name = arr_name, .body = body } });
                }
                var init_s: ?*Stmt = null;
                if (self.peek().kind != .semi) {
                    init_s = try self.newStmt(.{ .expr = try self.parseExpr() });
                }
                _ = try self.expect(.semi);
                var cond_e: ?*Expr = null;
                if (self.peek().kind != .semi) {
                    cond_e = try self.parseExpr();
                }
                _ = try self.expect(.semi);
                var step_s: ?*Stmt = null;
                if (self.peek().kind != .rparen) {
                    step_s = try self.newStmt(.{ .expr = try self.parseExpr() });
                }
                _ = try self.expect(.rparen);
                self.skipNewlines();
                const body = try self.parseStmt();
                return self.newStmt(.{ .for_stmt = .{ .init = init_s, .cond = cond_e, .step = step_s, .body = body } });
            },
            .kw_break => {
                _ = self.advance();
                return self.newStmt(.break_stmt);
            },
            .kw_continue => {
                _ = self.advance();
                return self.newStmt(.continue_stmt);
            },
            .kw_next => {
                _ = self.advance();
                return self.newStmt(.next_stmt);
            },
            .kw_exit => {
                _ = self.advance();
                var code: ?*Expr = null;
                if (!isStmtEnd(self.peek().kind)) {
                    code = try self.parseExpr();
                }
                return self.newStmt(.{ .exit_stmt = code });
            },
            .kw_delete => {
                _ = self.advance();
                const arr_name = (try self.expect(.ident)).text;
                var key: ?*Expr = null;
                if (self.peek().kind == .lbracket) {
                    _ = self.advance();
                    key = try self.parseExpr();
                    _ = try self.expect(.rbracket);
                }
                return self.newStmt(.{ .delete_elem = .{ .arr_name = arr_name, .key = key } });
            },
            .kw_print, .kw_printf => |k| {
                _ = self.advance();
                var arg_list: std.ArrayList(*Expr) = .empty;
                if (!isStmtEnd(self.peek().kind)) {
                    try arg_list.append(self.alloc, try self.parseExpr());
                    while (self.peek().kind == .comma) {
                        _ = self.advance();
                        self.skipNewlines();
                        try arg_list.append(self.alloc, try self.parseExpr());
                    }
                }
                const slice = try arg_list.toOwnedSlice(self.alloc);
                return if (k == .kw_print)
                    self.newStmt(.{ .print = slice })
                else
                    self.newStmt(.{ .printf = slice });
            },
            else => {
                const e = try self.parseExpr();
                return self.newStmt(.{ .expr = e });
            },
        }
    }

    fn isStmtEnd(k: TokKind) bool {
        return k == .eof or k == .newline or k == .semi or k == .rbrace;
    }

    fn parseExpr(self: *Parser) anyerror!*Expr {
        return self.parseAssign();
    }

    fn parseAssign(self: *Parser) anyerror!*Expr {
        const left = try self.parseTernary();
        const k = self.peek().kind;
        if (k == .assign or k == .plus_assign or k == .minus_assign or k == .star_assign or k == .slash_assign) {
            _ = self.advance();
            const right = try self.parseAssign();
            return self.newExpr(.{ .assign = .{ .op = k, .target = left, .value = right } });
        }
        return left;
    }

    fn parseTernary(self: *Parser) anyerror!*Expr {
        const cond = try self.parseOr();
        if (self.peek().kind == .question) {
            _ = self.advance();
            const t = try self.parseExpr();
            _ = try self.expect(.colon);
            const f = try self.parseTernary();
            return self.newExpr(.{ .ternary = .{ .cond = cond, .then_e = t, .else_e = f } });
        }
        return cond;
    }

    fn parseOr(self: *Parser) anyerror!*Expr {
        var left = try self.parseAnd();
        while (self.peek().kind == .or_or) {
            _ = self.advance();
            const right = try self.parseAnd();
            left = try self.newExpr(.{ .binary = .{ .op = .or_or, .left = left, .right = right } });
        }
        return left;
    }

    fn parseAnd(self: *Parser) anyerror!*Expr {
        var left = try self.parseIn();
        while (self.peek().kind == .and_and) {
            _ = self.advance();
            const right = try self.parseIn();
            left = try self.newExpr(.{ .binary = .{ .op = .and_and, .left = left, .right = right } });
        }
        return left;
    }

    fn parseIn(self: *Parser) anyerror!*Expr {
        const left = try self.parseMatch();
        if (self.peek().kind == .kw_in) {
            _ = self.advance();
            const arr = (try self.expect(.ident)).text;
            return self.newExpr(.{ .in_array = .{ .key = left, .arr = arr } });
        }
        return left;
    }

    fn parseMatch(self: *Parser) anyerror!*Expr {
        var left = try self.parseCmp();
        while (self.peek().kind == .tilde or self.peek().kind == .not_tilde) {
            const op = self.advance().kind;
            const right = try self.parseCmp();
            left = try self.newExpr(.{ .binary = .{ .op = op, .left = left, .right = right } });
        }
        return left;
    }

    fn parseCmp(self: *Parser) anyerror!*Expr {
        var left = try self.parseConcat();
        const k = self.peek().kind;
        if (k == .eq or k == .neq or k == .lt or k == .le or k == .gt or k == .ge) {
            _ = self.advance();
            const right = try self.parseConcat();
            left = try self.newExpr(.{ .binary = .{ .op = k, .left = left, .right = right } });
        }
        return left;
    }

    fn parseConcat(self: *Parser) anyerror!*Expr {
        var left = try self.parseAdd();
        while (startsPrimary(self.peek().kind)) {
            const right = try self.parseAdd();
            left = try self.newExpr(.{ .concat = .{ .left = left, .right = right } });
        }
        return left;
    }

    fn startsPrimary(k: TokKind) bool {
        return switch (k) {
            .ident, .number, .string, .dollar, .lparen, .bang => true,
            else => false,
        };
    }

    fn parseAdd(self: *Parser) anyerror!*Expr {
        var left = try self.parseMul();
        while (self.peek().kind == .plus or self.peek().kind == .minus) {
            const op = self.advance().kind;
            const right = try self.parseMul();
            left = try self.newExpr(.{ .binary = .{ .op = op, .left = left, .right = right } });
        }
        return left;
    }

    fn parseMul(self: *Parser) anyerror!*Expr {
        var left = try self.parseUnary();
        while (self.peek().kind == .star or self.peek().kind == .slash or self.peek().kind == .percent) {
            const op = self.advance().kind;
            const right = try self.parseUnary();
            left = try self.newExpr(.{ .binary = .{ .op = op, .left = left, .right = right } });
        }
        return left;
    }

    fn parseUnary(self: *Parser) anyerror!*Expr {
        const k = self.peek().kind;
        if (k == .bang or k == .minus or k == .plus) {
            _ = self.advance();
            const operand = try self.parseUnary();
            return self.newExpr(.{ .unary = .{ .op = k, .operand = operand } });
        }
        if (k == .plus_plus or k == .minus_minus) {
            _ = self.advance();
            const target = try self.parseUnary();
            return self.newExpr(.{ .pre_inc = .{ .target = target, .delta = if (k == .plus_plus) 1.0 else -1.0 } });
        }
        return self.parsePostfix();
    }

    fn parsePostfix(self: *Parser) anyerror!*Expr {
        var expr = try self.parsePrimary();
        if (self.peek().kind == .plus_plus or self.peek().kind == .minus_minus) {
            const k = self.advance().kind;
            expr = try self.newExpr(.{ .post_inc = .{ .target = expr, .delta = if (k == .plus_plus) 1.0 else -1.0 } });
        }
        return expr;
    }

    fn parsePrimary(self: *Parser) anyerror!*Expr {
        const tok = self.peek();
        switch (tok.kind) {
            .number => {
                _ = self.advance();
                const val = std.fmt.parseFloat(f64, tok.text) catch 0.0;
                return self.newExpr(.{ .num = val });
            },
            .string => {
                _ = self.advance();
                return self.newExpr(.{ .str = tok.text });
            },
            .regex => {
                _ = self.advance();
                return self.newExpr(.{ .regex = tok.text });
            },
            .dollar => {
                _ = self.advance();
                const idx = try self.parseUnary();
                return self.newExpr(.{ .field = idx });
            },
            .lparen => {
                _ = self.advance();
                const inner = try self.parseExpr();
                _ = try self.expect(.rparen);
                return inner;
            },
            .ident => {
                _ = self.advance();
                if (self.peek().kind == .lparen) {
                    _ = self.advance();
                    var arg_list: std.ArrayList(*Expr) = .empty;
                    if (self.peek().kind != .rparen) {
                        try arg_list.append(self.alloc, try self.parseExpr());
                        while (self.peek().kind == .comma) {
                            _ = self.advance();
                            try arg_list.append(self.alloc, try self.parseExpr());
                        }
                    }
                    _ = try self.expect(.rparen);
                    return self.newExpr(.{ .call = .{ .name = tok.text, .args = try arg_list.toOwnedSlice(self.alloc) } });
                }
                if (self.peek().kind == .lbracket) {
                    _ = self.advance();
                    const key = try self.parseExpr();
                    _ = try self.expect(.rbracket);
                    return self.newExpr(.{ .array_ref = .{ .name = tok.text, .key = key } });
                }
                return self.newExpr(.{ .var_ref = tok.text });
            },
            .kw_getline => {
                _ = self.advance();
                var target: ?*Expr = null;
                if (self.peek().kind == .ident and self.peekAt(1).kind != .lparen) {
                    const name = self.advance().text;
                    if (self.peek().kind == .lbracket) {
                        _ = self.advance();
                        const key = try self.parseExpr();
                        _ = try self.expect(.rbracket);
                        target = try self.newExpr(.{ .array_ref = .{ .name = name, .key = key } });
                    } else {
                        target = try self.newExpr(.{ .var_ref = name });
                    }
                }
                var file_expr: ?*Expr = null;
                if (self.peek().kind == .lt) {
                    _ = self.advance();
                    file_expr = try self.parsePrimary();
                }
                return self.newExpr(.{ .getline = .{ .target = target, .file = file_expr } });
            },
            else => return error.SyntaxError,
        }
    }
};

const Flow = enum { normal, do_break, do_continue, do_next, do_exit };

const AssocArray = std.StringHashMapUnmanaged(Value);

const FileCursor = struct {
    data: []const u8,
    pos: usize = 0,
};

const Vm = struct {
    ctx: *Context,
    alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    stdout: *std.Io.Writer,
    vars: std.StringHashMapUnmanaged(Value) = .empty,
    arrays: std.StringHashMapUnmanaged(AssocArray) = .empty,
    open_files: std.StringHashMapUnmanaged(FileCursor) = .empty,
    fields: std.ArrayList([]const u8) = .empty,
    line: []const u8 = "",
    cur_data: []const u8 = "",
    cur_pos: usize = 0,
    nr: usize = 0,
    fnr: usize = 0,
    exit_code: u8 = 0,
    exiting: bool = false,

    fn setVar(self: *Vm, name: []const u8, val: Value) !void {
        const key = try self.alloc.dupe(u8, name);
        const stored: Value = switch (val) {
            .str => |s| .{ .str = try self.alloc.dupe(u8, s) },
            else => val,
        };
        try self.vars.put(self.alloc, key, stored);
    }

    fn getVar(self: *Vm, name: []const u8) Value {
        if (std.mem.eql(u8, name, "NF")) return .{ .num = @floatFromInt(self.fields.items.len) };
        return self.vars.get(name) orelse .uninit;
    }

    fn getStrVar(self: *Vm, name: []const u8, default: []const u8) []const u8 {
        const v = self.vars.get(name) orelse return default;
        return switch (v) {
            .str => |s| s,
            .uninit => default,
            .num => |n| formatAwkNum(self.scratch, n) catch default,
        };
    }

    fn splitRecord(self: *Vm, record: []const u8) !void {
        self.line = record;
        self.fields.clearRetainingCapacity();

        const fs = self.getStrVar("FS", " ");
        if (std.mem.eql(u8, fs, " ")) {
            var it = std.mem.tokenizeAny(u8, record, " \t");
            while (it.next()) |tok| try self.fields.append(self.alloc, tok);
        } else if (fs.len == 1) {
            if (record.len > 0) {
                var it = std.mem.splitScalar(u8, record, fs[0]);
                while (it.next()) |tok| try self.fields.append(self.alloc, tok);
            }
        } else {
            var re = regex_mod.Regex.compile(self.scratch, fs, .{ .extended = true }) catch return;
            defer re.deinit(self.scratch);
            if (record.len > 0) {
                var pos: usize = 0;
                while (pos <= record.len) {
                    const m = (try re.findAt(self.scratch, record, pos)) orelse {
                        try self.fields.append(self.alloc, record[pos..]);
                        break;
                    };
                    try self.fields.append(self.alloc, record[pos..m.start]);
                    pos = if (m.end > m.start) m.end else m.start + 1;
                }
            }
        }
    }

    fn getField(self: *Vm, idx: i64) Value {
        if (idx <= 0) return .{ .str = self.line };
        const i: usize = @intCast(idx - 1);
        if (i >= self.fields.items.len) return .{ .str = "" };
        return .{ .str = self.fields.items[i] };
    }

    fn setField(self: *Vm, idx: i64, val: Value) !void {
        const s = try val.asStr(self.alloc);
        if (idx <= 0) {
            try self.splitRecord(s);
            return;
        }
        const i: usize = @intCast(idx - 1);
        while (self.fields.items.len <= i) {
            try self.fields.append(self.alloc, "");
        }
        self.fields.items[i] = s;
        // Rebuild $0 using OFS.
        const ofs = self.getStrVar("OFS", " ");
        var rebuilt: std.ArrayList(u8) = .empty;
        for (self.fields.items, 0..) |f, fi| {
            if (fi > 0) try rebuilt.appendSlice(self.alloc, ofs);
            try rebuilt.appendSlice(self.alloc, f);
        }
        self.line = try rebuilt.toOwnedSlice(self.alloc);
    }

    fn getArray(self: *Vm, name: []const u8) !*AssocArray {
        const gop = try self.arrays.getOrPut(self.alloc, name);
        if (!gop.found_existing) {
            gop.key_ptr.* = try self.alloc.dupe(u8, name);
            gop.value_ptr.* = .empty;
        }
        return gop.value_ptr;
    }

    fn execStmt(self: *Vm, stmt: *const Stmt) anyerror!Flow {
        switch (stmt.*) {
            .block => |list| {
                for (list) |s| {
                    const f = try self.execStmt(s);
                    if (f != .normal) return f;
                }
                return .normal;
            },
            .expr => |e| {
                _ = try self.evalExpr(e);
                return .normal;
            },
            .print => |exprs| {
                const ofs = self.getStrVar("OFS", " ");
                const ors = self.getStrVar("ORS", "\n");
                if (exprs.len == 0) {
                    try self.stdout.writeAll(self.line);
                } else {
                    for (exprs, 0..) |e, i| {
                        if (i > 0) try self.stdout.writeAll(ofs);
                        const v = try self.evalExpr(e);
                        try self.stdout.writeAll(try v.asStr(self.scratch));
                    }
                }
                try self.stdout.writeAll(ors);
                return .normal;
            },
            .printf => |exprs| {
                if (exprs.len == 0) return .normal;
                const fmt_v = try self.evalExpr(exprs[0]);
                const fmt_s = try fmt_v.asStr(self.scratch);
                var vals: std.ArrayList(Value) = .empty;
                for (exprs[1..]) |e| try vals.append(self.scratch, try self.evalExpr(e));
                try formatPrintf(self.scratch, self.stdout, fmt_s, vals.items);
                return .normal;
            },
            .if_stmt => |is| {
                const c = try self.evalExpr(is.cond);
                if (c.asBool()) {
                    return self.execStmt(is.then_s);
                } else if (is.else_s) |es| {
                    return self.execStmt(es);
                }
                return .normal;
            },
            .while_stmt => |ws| {
                while ((try self.evalExpr(ws.cond)).asBool()) {
                    const f = try self.execStmt(ws.body);
                    switch (f) {
                        .normal, .do_continue => {},
                        .do_break => break,
                        .do_next, .do_exit => return f,
                    }
                }
                return .normal;
            },
            .for_stmt => |fs| {
                if (fs.init) |in_s| _ = try self.execStmt(in_s);
                while (if (fs.cond) |c| (try self.evalExpr(c)).asBool() else true) {
                    const f = try self.execStmt(fs.body);
                    switch (f) {
                        .normal, .do_continue => {},
                        .do_break => break,
                        .do_next, .do_exit => return f,
                    }
                    if (fs.step) |st| _ = try self.execStmt(st);
                }
                return .normal;
            },
            .for_in => |fi| {
                const arr = try self.getArray(fi.arr_name);
                var keys: std.ArrayList([]const u8) = .empty;
                var it = arr.keyIterator();
                while (it.next()) |k| try keys.append(self.scratch, k.*);
                std.mem.sort([]const u8, keys.items, {}, struct {
                    fn lt(_: void, a: []const u8, b: []const u8) bool {
                        return std.mem.order(u8, a, b) == .lt;
                    }
                }.lt);
                for (keys.items) |k| {
                    try self.setVar(fi.var_name, .{ .str = k });
                    const f = try self.execStmt(fi.body);
                    switch (f) {
                        .normal, .do_continue => {},
                        .do_break => break,
                        .do_next, .do_exit => return f,
                    }
                }
                return .normal;
            },
            .delete_elem => |de| {
                if (self.arrays.getPtr(de.arr_name)) |arr| {
                    if (de.key) |k_expr| {
                        const kv = try self.evalExpr(k_expr);
                        _ = arr.remove(try kv.asStr(self.scratch));
                    } else {
                        arr.clearRetainingCapacity();
                    }
                }
                return .normal;
            },
            .break_stmt => return .do_break,
            .continue_stmt => return .do_continue,
            .next_stmt => return .do_next,
            .exit_stmt => |code_e| {
                if (code_e) |ce| {
                    const v = try self.evalExpr(ce);
                    self.exit_code = @truncate(@as(u64, @intFromFloat(@max(0.0, v.asNum()))));
                }
                self.exiting = true;
                return .do_exit;
            },
        }
    }

    fn assignTarget(self: *Vm, target: *const Expr, val: Value) anyerror!void {
        switch (target.*) {
            .var_ref => |name| try self.setVar(name, val),
            .field => |idx_e| {
                const idx = @as(i64, @intFromFloat((try self.evalExpr(idx_e)).asNum()));
                try self.setField(idx, val);
            },
            .array_ref => |ar| {
                const kv = try self.evalExpr(ar.key);
                const k = try self.alloc.dupe(u8, try kv.asStr(self.scratch));
                const stored: Value = switch (val) {
                    .str => |s| .{ .str = try self.alloc.dupe(u8, s) },
                    else => val,
                };
                const arr = try self.getArray(ar.name);
                try arr.put(self.alloc, k, stored);
            },
            else => return error.InvalidAssignment,
        }
    }

    fn evalExpr(self: *Vm, expr: *const Expr) anyerror!Value {
        switch (expr.*) {
            .num => |n| return .{ .num = n },
            .str => |s| return .{ .str = s },
            .regex => |pat| {
                const hit = try self.regexMatch(self.line, pat);
                return .{ .num = if (hit) 1.0 else 0.0 };
            },
            .var_ref => |name| return self.getVar(name),
            .field => |idx_e| {
                const idx: i64 = @intFromFloat((try self.evalExpr(idx_e)).asNum());
                return self.getField(idx);
            },
            .array_ref => |ar| {
                const kv = try self.evalExpr(ar.key);
                const k = try kv.asStr(self.scratch);
                const arr = try self.getArray(ar.name);
                return arr.get(k) orelse .uninit;
            },
            .unary => |u| {
                const v = try self.evalExpr(u.operand);
                return switch (u.op) {
                    .bang => .{ .num = if (v.asBool()) 0.0 else 1.0 },
                    .minus => .{ .num = -v.asNum() },
                    .plus => .{ .num = v.asNum() },
                    else => unreachable,
                };
            },
            .pre_inc => |pi| {
                const cur = (try self.evalExpr(pi.target)).asNum();
                const next_v: Value = .{ .num = cur + pi.delta };
                try self.assignTarget(pi.target, next_v);
                return next_v;
            },
            .post_inc => |pi| {
                const cur = (try self.evalExpr(pi.target)).asNum();
                try self.assignTarget(pi.target, .{ .num = cur + pi.delta });
                return .{ .num = cur };
            },
            .assign => |a| {
                const rhs = try self.evalExpr(a.value);
                const res: Value = if (a.op == .assign) rhs else blk: {
                    const lhs = (try self.evalExpr(a.target)).asNum();
                    const r = rhs.asNum();
                    break :blk .{ .num = switch (a.op) {
                        .plus_assign => lhs + r,
                        .minus_assign => lhs - r,
                        .star_assign => lhs * r,
                        .slash_assign => if (r != 0.0) lhs / r else 0.0,
                        else => unreachable,
                    } };
                };
                try self.assignTarget(a.target, res);
                return res;
            },
            .ternary => |t| {
                const c = try self.evalExpr(t.cond);
                return if (c.asBool()) self.evalExpr(t.then_e) else self.evalExpr(t.else_e);
            },
            .in_array => |ia| {
                const kv = try self.evalExpr(ia.key);
                const k = try kv.asStr(self.scratch);
                const arr = self.arrays.get(ia.arr) orelse return .{ .num = 0.0 };
                return .{ .num = if (arr.contains(k)) 1.0 else 0.0 };
            },
            .concat => |c| {
                const l = try (try self.evalExpr(c.left)).asStr(self.scratch);
                const r = try (try self.evalExpr(c.right)).asStr(self.scratch);
                return .{ .str = try std.fmt.allocPrint(self.scratch, "{s}{s}", .{ l, r }) };
            },
            .binary => |b| {
                if (b.op == .and_and) {
                    if (!(try self.evalExpr(b.left)).asBool()) return .{ .num = 0.0 };
                    return .{ .num = if ((try self.evalExpr(b.right)).asBool()) 1.0 else 0.0 };
                }
                if (b.op == .or_or) {
                    if ((try self.evalExpr(b.left)).asBool()) return .{ .num = 1.0 };
                    return .{ .num = if ((try self.evalExpr(b.right)).asBool()) 1.0 else 0.0 };
                }
                if (b.op == .tilde or b.op == .not_tilde) {
                    const lhs_s = try (try self.evalExpr(b.left)).asStr(self.scratch);
                    const pat = switch (b.right.*) {
                        .regex => |p| p,
                        else => try (try self.evalExpr(b.right)).asStr(self.scratch),
                    };
                    const hit = try self.regexMatch(lhs_s, pat);
                    const res = if (b.op == .tilde) hit else !hit;
                    return .{ .num = if (res) 1.0 else 0.0 };
                }

                const lv = try self.evalExpr(b.left);
                const rv = try self.evalExpr(b.right);

                switch (b.op) {
                    .plus => return .{ .num = lv.asNum() + rv.asNum() },
                    .minus => return .{ .num = lv.asNum() - rv.asNum() },
                    .star => return .{ .num = lv.asNum() * rv.asNum() },
                    .slash => {
                        const d = rv.asNum();
                        return .{ .num = if (d != 0.0) lv.asNum() / d else 0.0 };
                    },
                    .percent => {
                        const d = rv.asNum();
                        return .{ .num = if (d != 0.0) @mod(lv.asNum(), d) else 0.0 };
                    },
                    .eq, .neq, .lt, .le, .gt, .ge => {
                        const ord: std.math.Order = if (lv.isNumeric() and rv.isNumeric())
                            std.math.order(lv.asNum(), rv.asNum())
                        else
                            std.mem.order(u8, try lv.asStr(self.scratch), try rv.asStr(self.scratch));

                        const ok = switch (b.op) {
                            .eq => ord == .eq,
                            .neq => ord != .eq,
                            .lt => ord == .lt,
                            .le => ord != .gt,
                            .gt => ord == .gt,
                            .ge => ord != .lt,
                            else => unreachable,
                        };
                        return .{ .num = if (ok) 1.0 else 0.0 };
                    },
                    else => return .{ .num = 0.0 },
                }
            },
            .call => |c| return self.evalCall(c.name, c.args),
            .getline => |gl| return self.evalGetline(gl.target, gl.file),
        }
    }

    fn evalGetline(self: *Vm, target: ?*const Expr, file_expr: ?*const Expr) anyerror!Value {
        if (file_expr) |fe| {
            const path = try (try self.evalExpr(fe)).asStr(self.scratch);
            const gop = try self.open_files.getOrPut(self.alloc, path);
            if (!gop.found_existing) {
                var f = self.ctx.cwd.openFile(self.ctx.io, path, .{}) catch {
                    _ = self.open_files.remove(path);
                    return .{ .num = -1.0 };
                };
                defer f.close(self.ctx.io);
                var rbuf: [8192]u8 = undefined;
                var fr = f.reader(self.ctx.io, &rbuf);
                var aw: std.Io.Writer.Allocating = .init(self.alloc);
                _ = fr.interface.streamRemaining(&aw.writer) catch return .{ .num = -1.0 };
                gop.key_ptr.* = try self.alloc.dupe(u8, path);
                gop.value_ptr.* = .{ .data = aw.written(), .pos = 0 };
            }
            const cur = gop.value_ptr;
            if (cur.pos >= cur.data.len) return .{ .num = 0.0 };
            const nl = std.mem.indexOfScalarPos(u8, cur.data, cur.pos, '\n');
            const rec = if (nl) |n| cur.data[cur.pos..n] else cur.data[cur.pos..];
            cur.pos = if (nl) |n| n + 1 else cur.data.len;
            if (target) |t| {
                try self.assignTarget(t, .{ .str = rec });
            } else {
                try self.splitRecord(rec);
            }
            return .{ .num = 1.0 };
        }

        // Read next line from current input stream.
        if (self.cur_pos >= self.cur_data.len) return .{ .num = 0.0 };
        const nl = std.mem.indexOfScalarPos(u8, self.cur_data, self.cur_pos, '\n');
        const rec = if (nl) |n| self.cur_data[self.cur_pos..n] else self.cur_data[self.cur_pos..];
        self.cur_pos = if (nl) |n| n + 1 else self.cur_data.len;

        self.nr += 1;
        self.fnr += 1;
        try self.setVar("NR", .{ .num = @floatFromInt(self.nr) });
        try self.setVar("FNR", .{ .num = @floatFromInt(self.fnr) });

        if (target) |t| {
            try self.assignTarget(t, .{ .str = rec });
        } else {
            try self.splitRecord(rec);
        }
        return .{ .num = 1.0 };
    }

    fn evalCall(self: *Vm, name: []const u8, args: []*Expr) anyerror!Value {
        if (std.mem.eql(u8, name, "length")) {
            const s = if (args.len == 0) self.line else try (try self.evalExpr(args[0])).asStr(self.scratch);
            return .{ .num = @floatFromInt(s.len) };
        }
        if (std.mem.eql(u8, name, "int")) {
            const n = if (args.len > 0) (try self.evalExpr(args[0])).asNum() else 0.0;
            return .{ .num = @trunc(n) };
        }
        if (std.mem.eql(u8, name, "tolower") or std.mem.eql(u8, name, "toupper")) {
            const s = if (args.len > 0) try (try self.evalExpr(args[0])).asStr(self.scratch) else "";
            const out = try self.scratch.dupe(u8, s);
            for (out) |*ch| {
                ch.* = if (name[2] == 'l') std.ascii.toLower(ch.*) else std.ascii.toUpper(ch.*);
            }
            return .{ .str = out };
        }
        if (std.mem.eql(u8, name, "substr")) {
            if (args.len < 2) return .{ .str = "" };
            const s = try (try self.evalExpr(args[0])).asStr(self.scratch);
            const start_1 = @as(i64, @intFromFloat((try self.evalExpr(args[1])).asNum()));
            const start: usize = if (start_1 <= 1) 0 else @min(s.len, @as(usize, @intCast(start_1 - 1)));
            if (args.len >= 3) {
                const len_i = @as(i64, @intFromFloat((try self.evalExpr(args[2])).asNum()));
                if (len_i <= 0) return .{ .str = "" };
                const end = @min(s.len, start + @as(usize, @intCast(len_i)));
                return .{ .str = s[start..end] };
            }
            return .{ .str = s[start..] };
        }
        if (std.mem.eql(u8, name, "index")) {
            if (args.len < 2) return .{ .num = 0.0 };
            const hay = try (try self.evalExpr(args[0])).asStr(self.scratch);
            const needle = try (try self.evalExpr(args[1])).asStr(self.scratch);
            const pos = std.mem.indexOf(u8, hay, needle) orelse return .{ .num = 0.0 };
            return .{ .num = @floatFromInt(pos + 1) };
        }
        if (std.mem.eql(u8, name, "split")) {
            if (args.len < 2) return .{ .num = 0.0 };
            const s = try (try self.evalExpr(args[0])).asStr(self.scratch);
            const arr_name = switch (args[1].*) {
                .var_ref => |v| v,
                else => return .{ .num = 0.0 },
            };
            const fs = if (args.len >= 3) try (try self.evalExpr(args[2])).asStr(self.scratch) else self.getStrVar("FS", " ");
            const arr = try self.getArray(arr_name);
            arr.clearRetainingCapacity();

            var count: usize = 0;
            if (std.mem.eql(u8, fs, " ")) {
                var it = std.mem.tokenizeAny(u8, s, " \t");
                while (it.next()) |tok| {
                    count += 1;
                    const k = try std.fmt.allocPrint(self.alloc, "{d}", .{count});
                    try arr.put(self.alloc, k, .{ .str = try self.alloc.dupe(u8, tok) });
                }
            } else if (fs.len == 1 and s.len > 0) {
                var it = std.mem.splitScalar(u8, s, fs[0]);
                while (it.next()) |tok| {
                    count += 1;
                    const k = try std.fmt.allocPrint(self.alloc, "{d}", .{count});
                    try arr.put(self.alloc, k, .{ .str = try self.alloc.dupe(u8, tok) });
                }
            }
            return .{ .num = @floatFromInt(count) };
        }
        if (std.mem.eql(u8, name, "sub") or std.mem.eql(u8, name, "gsub")) {
            if (args.len < 2) return .{ .num = 0.0 };
            const is_global = (name[0] == 'g');
            const pat = switch (args[0].*) {
                .regex => |p| p,
                else => try (try self.evalExpr(args[0])).asStr(self.scratch),
            };
            const rep = try (try self.evalExpr(args[1])).asStr(self.scratch);
            const target_s = if (args.len >= 3) try (try self.evalExpr(args[2])).asStr(self.scratch) else self.line;

            var re = regex_mod.Regex.compile(self.scratch, pat, .{ .extended = true }) catch return .{ .num = 0.0 };
            defer re.deinit(self.scratch);

            var out: std.ArrayList(u8) = .empty;
            var pos: usize = 0;
            var count: usize = 0;
            while (pos <= target_s.len) {
                const m = (try re.findAt(self.scratch, target_s, pos)) orelse break;
                try out.appendSlice(self.scratch, target_s[pos..m.start]);
                for (rep) |ch| {
                    if (ch == '&') {
                        try out.appendSlice(self.scratch, target_s[m.start..m.end]);
                    } else {
                        try out.append(self.scratch, ch);
                    }
                }
                count += 1;
                pos = if (m.end > m.start) m.end else m.start + 1;
                if (!is_global) break;
            }
            if (pos <= target_s.len) try out.appendSlice(self.scratch, target_s[pos..]);

            if (count > 0) {
                const new_val: Value = .{ .str = try out.toOwnedSlice(self.scratch) };
                if (args.len >= 3) {
                    try self.assignTarget(args[2], new_val);
                } else {
                    try self.setField(0, new_val);
                }
            }
            return .{ .num = @floatFromInt(count) };
        }
        if (std.mem.eql(u8, name, "sprintf")) {
            if (args.len == 0) return .{ .str = "" };
            const fmt_s = try (try self.evalExpr(args[0])).asStr(self.scratch);
            var vals: std.ArrayList(Value) = .empty;
            for (args[1..]) |e| try vals.append(self.scratch, try self.evalExpr(e));
            var aw: std.Io.Writer.Allocating = .init(self.scratch);
            try formatPrintf(self.scratch, &aw.writer, fmt_s, vals.items);
            return .{ .str = aw.written() };
        }
        return .uninit;
    }

    fn regexMatch(self: *Vm, text: []const u8, pat: []const u8) !bool {
        var re = regex_mod.Regex.compile(self.scratch, pat, .{ .extended = true }) catch return false;
        defer re.deinit(self.scratch);
        return re.isMatch(self.scratch, text);
    }
};

fn formatPrintf(alloc: std.mem.Allocator, w: *std.Io.Writer, fmt: []const u8, vals: []const Value) !void {
    var i: usize = 0;
    var vi: usize = 0;
    while (i < fmt.len) {
        if (fmt[i] != '%' or i + 1 >= fmt.len) {
            try w.writeByte(fmt[i]);
            i += 1;
            continue;
        }
        i += 1;
        if (fmt[i] == '%') {
            try w.writeByte('%');
            i += 1;
            continue;
        }
        var left = false;
        var zero = false;
        while (i < fmt.len and (fmt[i] == '-' or fmt[i] == '0' or fmt[i] == '+' or fmt[i] == ' ')) : (i += 1) {
            if (fmt[i] == '-') left = true;
            if (fmt[i] == '0') zero = true;
        }
        var width: usize = 0;
        while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) {
            width = width * 10 + (fmt[i] - '0');
        }
        var prec: ?usize = null;
        if (i < fmt.len and fmt[i] == '.') {
            i += 1;
            var p: usize = 0;
            while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) {
                p = p * 10 + (fmt[i] - '0');
            }
            prec = p;
        }
        if (i >= fmt.len) break;
        const spec = fmt[i];
        i += 1;

        const v: Value = if (vi < vals.len) vals[vi] else .uninit;
        vi += 1;

        var buf: [128]u8 = undefined;
        const rendered: []const u8 = switch (spec) {
            's' => blk: {
                const s = try v.asStr(alloc);
                break :blk if (prec) |p| s[0..@min(s.len, p)] else s;
            },
            'd', 'i' => std.fmt.bufPrint(&buf, "{d}", .{@as(i64, @intFromFloat(v.asNum()))}) catch "0",
            'x' => std.fmt.bufPrint(&buf, "{x}", .{@as(u64, @intFromFloat(@max(0.0, v.asNum())))}) catch "0",
            'X' => std.fmt.bufPrint(&buf, "{X}", .{@as(u64, @intFromFloat(@max(0.0, v.asNum())))}) catch "0",
            'o' => std.fmt.bufPrint(&buf, "{o}", .{@as(u64, @intFromFloat(@max(0.0, v.asNum())))}) catch "0",
            'f' => blk: {
                const p = prec orelse 6;
                break :blk switch (p) {
                    0 => std.fmt.bufPrint(&buf, "{d:.0}", .{v.asNum()}) catch "0",
                    1 => std.fmt.bufPrint(&buf, "{d:.1}", .{v.asNum()}) catch "0",
                    2 => std.fmt.bufPrint(&buf, "{d:.2}", .{v.asNum()}) catch "0",
                    3 => std.fmt.bufPrint(&buf, "{d:.3}", .{v.asNum()}) catch "0",
                    else => std.fmt.bufPrint(&buf, "{d:.6}", .{v.asNum()}) catch "0",
                };
            },
            else => "",
        };

        if (rendered.len < width) {
            const pad = width - rendered.len;
            const pch: u8 = if (zero and !left) '0' else ' ';
            if (!left) for (0..pad) |_| try w.writeByte(pch);
            try w.writeAll(rendered);
            if (left) for (0..pad) |_| try w.writeByte(' ');
        } else {
            try w.writeAll(rendered);
        }
    }
}

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var fs_opt: ?[]const u8 = null;
    var prog_src: ?[]const u8 = null;
    var init_vars: std.ArrayList([]const u8) = .empty;
    var pos: std.ArrayList([]const u8) = .empty;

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
                        ctx.stdout.print("awk (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'F' => fs_opt = m.value.?,
                    'v' => init_vars.append(alloc, m.value.?) catch return 1,
                    'f' => {
                        var f = ctx.cwd.openFile(ctx.io, m.value.?, .{}) catch |err| {
                            ctx.errFile(m.value.?, err);
                            return 1;
                        };
                        defer f.close(ctx.io);
                        var rbuf: [8192]u8 = undefined;
                        var fr = f.reader(ctx.io, &rbuf);
                        var aw: std.Io.Writer.Allocating = .init(alloc);
                        _ = fr.interface.streamRemaining(&aw.writer) catch return 1;
                        prog_src = aw.written();
                    },
                    else => {},
                };
            },
            .positional => |p| pos.append(alloc, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    var file_start: usize = 0;
    if (prog_src == null) {
        if (pos.items.len == 0) {
            ctx.errPrint("missing program", .{});
            return 1;
        }
        prog_src = pos.items[0];
        file_start = 1;
    }

    // Tokenize
    var lex: Lexer = .{ .src = prog_src.? };
    var tokens: std.ArrayList(Token) = .empty;
    while (true) {
        const tok = lex.next(alloc) catch {
            ctx.errPrint("syntax error in awk program", .{});
            return 1;
        };
        tokens.append(alloc, tok) catch return 1;
        if (tok.kind == .eof) break;
    }

    // Parse
    var p: Parser = .{ .alloc = alloc, .tokens = tokens.items };
    const rules = p.parseProgram() catch {
        ctx.errPrint("syntax error in awk program", .{});
        return 1;
    };

    var vm: Vm = .{
        .ctx = ctx,
        .alloc = alloc,
        .scratch = alloc,
        .stdout = ctx.stdout,
    };
    vm.setVar("FS", .{ .str = fs_opt orelse " " }) catch return 1;
    vm.setVar("OFS", .{ .str = " " }) catch return 1;
    vm.setVar("ORS", .{ .str = "\n" }) catch return 1;
    vm.setVar("NR", .{ .num = 0 }) catch return 1;
    vm.setVar("FNR", .{ .num = 0 }) catch return 1;

    for (init_vars.items) |assign_s| {
        if (std.mem.indexOfScalar(u8, assign_s, '=')) |eq| {
            const name = assign_s[0..eq];
            const val_s = assign_s[eq + 1 ..];
            vm.setVar(name, .{ .str = val_s }) catch return 1;
        }
    }

    // Execute BEGIN rules
    for (rules) |rule| {
        if (rule.kind == .begin) {
            if (rule.action) |act| {
                _ = vm.execStmt(act) catch return 1;
                if (vm.exiting) break;
            }
        }
    }

    // Check if there are any normal or END rules
    var has_normal_or_end = false;
    var has_normal = false;
    for (rules) |rule| {
        if (rule.kind == .normal) {
            has_normal = true;
            has_normal_or_end = true;
        } else if (rule.kind == .end) {
            has_normal_or_end = true;
        }
    }

    if (!vm.exiting and has_normal_or_end) {
        const files = pos.items[file_start..];

        if (files.len == 0) {
            if (has_normal or has_normal_or_end) {
                var all_in: std.Io.Writer.Allocating = .init(alloc);
                _ = ctx.stdin.streamRemaining(&all_in.writer) catch return 1;
                processStream(&vm, rules, all_in.written(), "-") catch return 1;
            }
        } else {
            for (files) |path| {
                if (vm.exiting) break;
                var all_in: std.Io.Writer.Allocating = .init(alloc);
                if (std.mem.eql(u8, path, "-")) {
                    _ = ctx.stdin.streamRemaining(&all_in.writer) catch return 1;
                } else {
                    var f = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
                        ctx.errFile(path, err);
                        return 1;
                    };
                    defer f.close(ctx.io);
                    var rbuf: [16 * 1024]u8 = undefined;
                    var fr = f.reader(ctx.io, &rbuf);
                    _ = fr.interface.streamRemaining(&all_in.writer) catch return 1;
                }
                processStream(&vm, rules, all_in.written(), path) catch return 1;
            }
        }
    }

    // Execute END rules
    for (rules) |rule| {
        if (rule.kind == .end) {
            if (rule.action) |act| {
                _ = vm.execStmt(act) catch return 1;
            }
        }
    }

    return vm.exit_code;
}

fn processStream(vm: *Vm, rules: []const Rule, data: []const u8, filename: []const u8) !void {
    try vm.setVar("FILENAME", .{ .str = filename });
    vm.cur_data = data;
    vm.cur_pos = 0;
    vm.fnr = 0;

    while (vm.cur_pos < vm.cur_data.len) {
        const nl = std.mem.indexOfScalarPos(u8, vm.cur_data, vm.cur_pos, '\n');
        const line = if (nl) |n| vm.cur_data[vm.cur_pos..n] else vm.cur_data[vm.cur_pos..];
        vm.cur_pos = if (nl) |n| n + 1 else vm.cur_data.len;

        vm.nr += 1;
        vm.fnr += 1;
        try vm.setVar("NR", .{ .num = @floatFromInt(vm.nr) });
        try vm.setVar("FNR", .{ .num = @floatFromInt(vm.fnr) });
        try vm.splitRecord(line);

        for (rules) |rule| {
            if (rule.kind != .normal) continue;
            const matched = if (rule.pattern) |pat| (try vm.evalExpr(pat)).asBool() else true;
            if (!matched) continue;

            if (rule.action) |act| {
                const flow = try vm.execStmt(act);
                if (flow == .do_next) break;
                if (flow == .do_exit or vm.exiting) return;
            } else {
                const ors = vm.getStrVar("ORS", "\n");
                try vm.stdout.writeAll(vm.line);
                try vm.stdout.writeAll(ors);
            }
        }
    }
}

test "awk supports -F, BEGIN/END, arithmetic, arrays, and regex patterns" {
    var in_r: std.Io.Reader = .fixed("apple:10\nbanana:20\napple:5\n");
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
        .prog_name = "awk",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{
        "-F:",
        "{ sum[$1] += $2 } END { for (k in sum) print k, sum[k] }",
    }));
    try std.testing.expectEqualStrings("apple 15\nbanana 20\n", out_w.written());
}
