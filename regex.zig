const std = @import("std");

pub const max_groups = 10; // group 0 = full match, groups 1..9 = capture groups

pub const Span = struct {
    start: usize,
    end: usize,
};

pub const Match = struct {
    start: usize,
    end: usize,
    groups: [max_groups]?Span = @splat(null),
};

pub const CompileOptions = struct {
    extended: bool = true, // true = ERE, false = BRE
    ignore_case: bool = false,
};

pub const CompileError = error{
    InvalidPattern,
    UnmatchedParen,
    UnmatchedBracket,
    InvalidQuantifier,
    OutOfMemory,
};

const BitSet256 = [32]u8;

fn bitsetEmpty() BitSet256 {
    return @splat(0);
}

fn bitsetSet(bs: *BitSet256, ch: u8) void {
    bs[ch >> 3] |= @as(u8, 1) << @truncate(ch & 7);
}

fn bitsetTest(bs: *const BitSet256, ch: u8) bool {
    return (bs[ch >> 3] & (@as(u8, 1) << @truncate(ch & 7))) != 0;
}

fn bitsetInvert(bs: *BitSet256) void {
    for (bs) |*b| b.* = ~b.*;
}

const Inst = union(enum) {
    char: u8,
    any,
    class: usize,
    anchor_start,
    anchor_end,
    backref: u8,
    jmp: usize,
    split: struct { a: usize, b: usize },
    save: u8,
    match,
};

pub const Regex = struct {
    insts: []Inst,
    classes: []BitSet256,
    ignore_case: bool,
    has_backref: bool,
    num_groups: u8,

    pub fn compile(allocator: std.mem.Allocator, pattern: []const u8, opts: CompileOptions) CompileError!Regex {
        var c: Compiler = .{
            .allocator = allocator,
            .pattern = pattern,
            .opts = opts,
        };
        errdefer c.deinit();

        try c.insts.append(allocator, .{ .save = 0 });
        try c.parseAlt();
        if (c.pos < c.pattern.len) return error.UnmatchedParen;
        try c.insts.append(allocator, .{ .save = 1 });
        try c.insts.append(allocator, .match);

        return .{
            .insts = try c.insts.toOwnedSlice(allocator),
            .classes = try c.classes.toOwnedSlice(allocator),
            .ignore_case = opts.ignore_case,
            .has_backref = c.has_backref,
            .num_groups = c.next_group,
        };
    }

    pub fn deinit(self: *Regex, allocator: std.mem.Allocator) void {
        allocator.free(self.insts);
        allocator.free(self.classes);
    }

    pub fn isMatch(self: *const Regex, allocator: std.mem.Allocator, text: []const u8) !bool {
        return (try self.findAt(allocator, text, 0)) != null;
    }

    pub fn find(self: *const Regex, allocator: std.mem.Allocator, text: []const u8) !?Match {
        return self.findAt(allocator, text, 0);
    }

    pub fn findAt(self: *const Regex, allocator: std.mem.Allocator, text: []const u8, start_pos: usize) !?Match {
        if (start_pos > text.len) return null;
        if (self.has_backref) {
            return self.findAtBacktrack(text, start_pos);
        }
        return self.findAtPike(allocator, text, start_pos);
    }

    fn findAtPike(self: *const Regex, allocator: std.mem.Allocator, text: []const u8, start_pos: usize) !?Match {
        const Thread = struct {
            pc: usize,
            slots: [max_groups * 2]?usize,
        };

        var cur: std.ArrayList(Thread) = .empty;
        defer cur.deinit(allocator);
        var next: std.ArrayList(Thread) = .empty;
        defer next.deinit(allocator);

        const visited = try allocator.alloc(u32, self.insts.len);
        defer allocator.free(visited);
        @memset(visited, 0);
        var gen: u32 = 1;

        var best: ?Match = null;

        var sp: usize = start_pos;
        while (sp <= text.len) : (sp += 1) {
            // Only spawn new start threads while we haven't found any match yet
            // (any later start position would have start > best.start).
            if (best == null) {
                var empty_slots: [max_groups * 2]?usize = @splat(null);
                try self.addThread(allocator, &cur, visited, gen, 0, &empty_slots, text, sp);
            }

            if (cur.items.len == 0) break;

            gen +%= 1;
            if (gen == 0) {
                @memset(visited, 0);
                gen = 1;
            }
            next.clearRetainingCapacity();

            for (cur.items) |th| {
                // Prune threads whose start position is strictly after our best leftmost match.
                if (best) |b| {
                    if (th.slots[0]) |ts| {
                        if (ts > b.start) continue;
                    }
                }
                switch (self.insts[th.pc]) {
                    .match => {
                        const cand = buildMatch(th.slots);
                        if (best == null or
                            cand.start < best.?.start or
                            (cand.start == best.?.start and cand.end > best.?.end))
                        {
                            best = cand;
                        }
                    },
                    .char => |ch| {
                        if (sp < text.len and charMatches(text[sp], ch, self.ignore_case)) {
                            var slots = th.slots;
                            try self.addThread(allocator, &next, visited, gen, th.pc + 1, &slots, text, sp + 1);
                        }
                    },
                    .any => {
                        if (sp < text.len and text[sp] != '\n') {
                            var slots = th.slots;
                            try self.addThread(allocator, &next, visited, gen, th.pc + 1, &slots, text, sp + 1);
                        }
                    },
                    .class => |cls_idx| {
                        if (sp < text.len and self.classMatches(cls_idx, text[sp])) {
                            var slots = th.slots;
                            try self.addThread(allocator, &next, visited, gen, th.pc + 1, &slots, text, sp + 1);
                        }
                    },
                    else => {},
                }
            }

            std.mem.swap(std.ArrayList(Thread), &cur, &next);
        }

        return best;
    }

    fn findAtBacktrack(self: *const Regex, text: []const u8, start_pos: usize) ?Match {
        var sp: usize = start_pos;
        while (sp <= text.len) : (sp += 1) {
            var slots: [max_groups * 2]?usize = @splat(null);
            var best: ?Match = null;
            var steps: usize = 0;
            self.btExec(0, text, sp, &slots, &best, &steps);
            if (best != null) return best;
        }
        return null;
    }

    fn btExec(
        self: *const Regex,
        pc: usize,
        text: []const u8,
        sp: usize,
        slots: *[max_groups * 2]?usize,
        best: *?Match,
        steps: *usize,
    ) void {
        if (steps.* > 200_000) return;
        steps.* += 1;

        switch (self.insts[pc]) {
            .match => {
                const cand = buildMatch(slots.*);
                if (best.* == null or cand.end > best.*.?.end) {
                    best.* = cand;
                }
            },
            .jmp => |t| self.btExec(t, text, sp, slots, best, steps),
            .split => |s| {
                var saved = slots.*;
                self.btExec(s.a, text, sp, &saved, best, steps);
                var saved2 = slots.*;
                self.btExec(s.b, text, sp, &saved2, best, steps);
            },
            .save => |slot_idx| {
                const old = slots[slot_idx];
                slots[slot_idx] = sp;
                self.btExec(pc + 1, text, sp, slots, best, steps);
                slots[slot_idx] = old;
            },
            .anchor_start => {
                if (sp == 0) self.btExec(pc + 1, text, sp, slots, best, steps);
            },
            .anchor_end => {
                if (sp == text.len) self.btExec(pc + 1, text, sp, slots, best, steps);
            },
            .char => |ch| {
                if (sp < text.len and charMatches(text[sp], ch, self.ignore_case)) {
                    self.btExec(pc + 1, text, sp + 1, slots, best, steps);
                }
            },
            .any => {
                if (sp < text.len and text[sp] != '\n') {
                    self.btExec(pc + 1, text, sp + 1, slots, best, steps);
                }
            },
            .class => |cls_idx| {
                if (sp < text.len and self.classMatches(cls_idx, text[sp])) {
                    self.btExec(pc + 1, text, sp + 1, slots, best, steps);
                }
            },
            .backref => |g| {
                if (g >= max_groups) return;
                const gs = slots[g * 2] orelse return;
                const ge = slots[g * 2 + 1] orelse return;
                const ref = text[gs..ge];
                if (sp + ref.len > text.len) return;
                const slice = text[sp .. sp + ref.len];
                const eq = if (self.ignore_case)
                    std.ascii.eqlIgnoreCase(slice, ref)
                else
                    std.mem.eql(u8, slice, ref);
                if (eq) {
                    self.btExec(pc + 1, text, sp + ref.len, slots, best, steps);
                }
            },
        }
    }

    fn classMatches(self: *const Regex, cls_idx: usize, ch: u8) bool {
        if (bitsetTest(&self.classes[cls_idx], ch)) return true;
        if (!self.ignore_case) return false;
        return bitsetTest(&self.classes[cls_idx], std.ascii.toLower(ch)) or
            bitsetTest(&self.classes[cls_idx], std.ascii.toUpper(ch));
    }

    fn addThread(
        self: *const Regex,
        allocator: std.mem.Allocator,
        list: anytype,
        visited: []u32,
        gen: u32,
        pc: usize,
        slots: *[max_groups * 2]?usize,
        text: []const u8,
        sp: usize,
    ) !void {
        if (visited[pc] == gen) return;
        visited[pc] = gen;

        switch (self.insts[pc]) {
            .jmp => |target| {
                try self.addThread(allocator, list, visited, gen, target, slots, text, sp);
            },
            .split => |s| {
                var slots_a = slots.*;
                try self.addThread(allocator, list, visited, gen, s.a, &slots_a, text, sp);
                var slots_b = slots.*;
                try self.addThread(allocator, list, visited, gen, s.b, &slots_b, text, sp);
            },
            .save => |slot_idx| {
                const old = slots[slot_idx];
                slots[slot_idx] = sp;
                try self.addThread(allocator, list, visited, gen, pc + 1, slots, text, sp);
                slots[slot_idx] = old;
            },
            .anchor_start => {
                if (sp == 0) {
                    try self.addThread(allocator, list, visited, gen, pc + 1, slots, text, sp);
                }
            },
            .anchor_end => {
                if (sp == text.len) {
                    try self.addThread(allocator, list, visited, gen, pc + 1, slots, text, sp);
                }
            },
            else => {
                try list.append(allocator, .{ .pc = pc, .slots = slots.* });
            },
        }
    }
};

fn buildMatch(slots: [max_groups * 2]?usize) Match {
    var m: Match = .{
        .start = slots[0] orelse 0,
        .end = slots[1] orelse 0,
    };
    for (0..max_groups) |g| {
        if (slots[g * 2]) |s| {
            if (slots[g * 2 + 1]) |e| {
                m.groups[g] = .{ .start = s, .end = e };
            }
        }
    }
    return m;
}

fn charMatches(a: u8, b: u8, ignore_case: bool) bool {
    if (a == b) return true;
    if (!ignore_case) return false;
    return std.ascii.toLower(a) == std.ascii.toLower(b);
}

const Compiler = struct {
    allocator: std.mem.Allocator,
    pattern: []const u8,
    opts: CompileOptions,
    pos: usize = 0,
    next_group: u8 = 1,
    has_backref: bool = false,
    at_expr_start: bool = true,
    insts: std.ArrayList(Inst) = .empty,
    classes: std.ArrayList(BitSet256) = .empty,

    fn deinit(self: *Compiler) void {
        self.insts.deinit(self.allocator);
        self.classes.deinit(self.allocator);
    }

    fn isAltOp(self: *const Compiler) bool {
        if (self.opts.extended) {
            return self.pos < self.pattern.len and self.pattern[self.pos] == '|';
        }
        return self.pos + 1 < self.pattern.len and self.pattern[self.pos] == '\\' and self.pattern[self.pos + 1] == '|';
    }

    fn isGroupClose(self: *const Compiler) bool {
        if (self.opts.extended) {
            return self.pos < self.pattern.len and self.pattern[self.pos] == ')';
        }
        return self.pos + 1 < self.pattern.len and self.pattern[self.pos] == '\\' and self.pattern[self.pos + 1] == ')';
    }

    fn parseAlt(self: *Compiler) CompileError!void {
        const start = self.insts.items.len;
        self.at_expr_start = true;
        try self.parseConcat();

        while (self.isAltOp()) {
            self.pos += if (self.opts.extended) 1 else 2;

            try self.insts.insert(self.allocator, start, .{ .split = .{ .a = start + 1, .b = 0 } });
            self.shiftTargets(start + 1, 1);

            const jmp_pos = self.insts.items.len;
            try self.insts.append(self.allocator, .{ .jmp = 0 });

            const second_start = self.insts.items.len;
            self.insts.items[start].split.b = second_start;

            self.at_expr_start = true;
            try self.parseConcat();
            self.insts.items[jmp_pos].jmp = self.insts.items.len;
        }
    }

    fn parseConcat(self: *Compiler) CompileError!void {
        while (self.pos < self.pattern.len) {
            if (self.isAltOp() or self.isGroupClose()) break;
            try self.parseAtomWithQuantifier();
        }
    }

    fn parseAtomWithQuantifier(self: *Compiler) CompileError!void {
        const atom_start = self.insts.items.len;
        try self.parseAtom();
        const atom_end = self.insts.items.len;
        if (atom_start == atom_end) return;

        if (self.pos >= self.pattern.len) return;
        const ch = self.pattern[self.pos];

        if (ch == '*') {
            self.pos += 1;
            try self.wrapStar(atom_start);
        } else if (self.opts.extended and ch == '+') {
            self.pos += 1;
            try self.wrapPlus(atom_start);
        } else if (!self.opts.extended and ch == '\\' and self.pos + 1 < self.pattern.len and self.pattern[self.pos + 1] == '+') {
            self.pos += 2;
            try self.wrapPlus(atom_start);
        } else if (self.opts.extended and ch == '?') {
            self.pos += 1;
            try self.wrapQuest(atom_start);
        } else if (!self.opts.extended and ch == '\\' and self.pos + 1 < self.pattern.len and self.pattern[self.pos + 1] == '?') {
            self.pos += 2;
            try self.wrapQuest(atom_start);
        } else if ((self.opts.extended and ch == '{') or
            (!self.opts.extended and ch == '\\' and self.pos + 1 < self.pattern.len and self.pattern[self.pos + 1] == '{'))
        {
            const brace_pos = self.pos;
            if (try self.tryParseBraces()) |bounds| {
                try self.expandBounds(atom_start, atom_end, bounds.min, bounds.max);
            } else {
                self.pos = brace_pos;
            }
        }
    }

    fn wrapStar(self: *Compiler, atom_start: usize) CompileError!void {
        try self.insts.insert(self.allocator, atom_start, .{ .split = .{ .a = atom_start + 1, .b = 0 } });
        self.shiftTargets(atom_start + 1, 1);
        try self.insts.append(self.allocator, .{ .jmp = atom_start });
        self.insts.items[atom_start].split.b = self.insts.items.len;
    }

    fn wrapPlus(self: *Compiler, atom_start: usize) CompileError!void {
        const end = self.insts.items.len;
        try self.insts.append(self.allocator, .{ .split = .{ .a = atom_start, .b = end + 1 } });
    }

    fn wrapQuest(self: *Compiler, atom_start: usize) CompileError!void {
        try self.insts.insert(self.allocator, atom_start, .{ .split = .{ .a = atom_start + 1, .b = 0 } });
        self.shiftTargets(atom_start + 1, 1);
        self.insts.items[atom_start].split.b = self.insts.items.len;
    }

    fn tryParseBraces(self: *Compiler) CompileError!?struct { min: usize, max: ?usize } {
        const saved = self.pos;
        self.pos += if (self.opts.extended) 1 else 2;

        const min_start = self.pos;
        while (self.pos < self.pattern.len and std.ascii.isDigit(self.pattern[self.pos])) : (self.pos += 1) {}
        if (self.pos == min_start) {
            self.pos = saved;
            return null;
        }
        const min = std.fmt.parseInt(usize, self.pattern[min_start..self.pos], 10) catch return error.InvalidQuantifier;
        var max: ?usize = min;

        if (self.pos < self.pattern.len and self.pattern[self.pos] == ',') {
            self.pos += 1;
            const max_start = self.pos;
            while (self.pos < self.pattern.len and std.ascii.isDigit(self.pattern[self.pos])) : (self.pos += 1) {}
            if (self.pos == max_start) {
                max = null;
            } else {
                max = std.fmt.parseInt(usize, self.pattern[max_start..self.pos], 10) catch return error.InvalidQuantifier;
                if (max.? < min) return error.InvalidQuantifier;
            }
        }

        if (self.opts.extended) {
            if (self.pos >= self.pattern.len or self.pattern[self.pos] != '}') {
                self.pos = saved;
                return null;
            }
            self.pos += 1;
        } else {
            if (self.pos + 1 >= self.pattern.len or self.pattern[self.pos] != '\\' or self.pattern[self.pos + 1] != '}') {
                self.pos = saved;
                return null;
            }
            self.pos += 2;
        }

        if (min > 256 or (max != null and max.? > 256)) return error.InvalidQuantifier;
        return .{ .min = min, .max = max };
    }

    fn expandBounds(self: *Compiler, atom_start: usize, atom_end: usize, min: usize, max: ?usize) CompileError!void {
        const orig = try self.allocator.dupe(Inst, self.insts.items[atom_start..atom_end]);
        defer self.allocator.free(orig);

        self.insts.shrinkRetainingCapacity(atom_start);

        for (0..min) |_| {
            try self.appendClone(orig, atom_start);
        }

        if (max) |m| {
            for (0..(m - min)) |_| {
                const sub_start = self.insts.items.len;
                try self.appendClone(orig, atom_start);
                try self.wrapQuest(sub_start);
            }
        } else {
            const sub_start = self.insts.items.len;
            try self.appendClone(orig, atom_start);
            try self.wrapStar(sub_start);
        }
    }

    fn appendClone(self: *Compiler, orig: []const Inst, orig_base: usize) CompileError!void {
        const new_base = self.insts.items.len;
        const delta: isize = @as(isize, @intCast(new_base)) - @as(isize, @intCast(orig_base));
        for (orig) |inst| {
            var copy = inst;
            switch (copy) {
                .jmp => |*t| t.* = @intCast(@as(isize, @intCast(t.*)) + delta),
                .split => |*s| {
                    s.a = @intCast(@as(isize, @intCast(s.a)) + delta);
                    s.b = @intCast(@as(isize, @intCast(s.b)) + delta);
                },
                else => {},
            }
            try self.insts.append(self.allocator, copy);
        }
    }

    fn shiftTargets(self: *Compiler, from: usize, delta: usize) void {
        for (self.insts.items[from..]) |*inst| {
            switch (inst.*) {
                .jmp => |*t| t.* += delta,
                .split => |*s| {
                    s.a += delta;
                    s.b += delta;
                },
                else => {},
            }
        }
    }

    fn isAtBreEnd(self: *const Compiler) bool {
        if (self.pos + 1 == self.pattern.len) return true;
        if (self.pos + 2 < self.pattern.len and
            self.pattern[self.pos + 1] == '\\' and
            self.pattern[self.pos + 2] == ')')
        {
            return true;
        }
        return false;
    }

    fn parseAtom(self: *Compiler) CompileError!void {
        const ch = self.pattern[self.pos];
        const was_start = self.at_expr_start;
        self.at_expr_start = false;

        if (ch == '^') {
            self.pos += 1;
            if (self.opts.extended or was_start) {
                try self.insts.append(self.allocator, .anchor_start);
            } else {
                try self.insts.append(self.allocator, .{ .char = '^' });
            }
            return;
        }
        if (ch == '$') {
            const is_anchor = self.opts.extended or self.isAtBreEnd();
            self.pos += 1;
            if (is_anchor) {
                try self.insts.append(self.allocator, .anchor_end);
            } else {
                try self.insts.append(self.allocator, .{ .char = '$' });
            }
            return;
        }
        if (ch == '.') {
            self.pos += 1;
            try self.insts.append(self.allocator, .any);
            return;
        }
        if (ch == '[') {
            try self.parseBracket();
            return;
        }

        // Group open
        if (self.opts.extended and ch == '(') {
            self.pos += 1;
            try self.parseGroup();
            return;
        }
        if (!self.opts.extended and ch == '\\' and self.pos + 1 < self.pattern.len and self.pattern[self.pos + 1] == '(') {
            self.pos += 2;
            try self.parseGroup();
            return;
        }

        // Escaped char, backreference \1..\9, or shorthand class
        if (ch == '\\') {
            self.pos += 1;
            if (self.pos >= self.pattern.len) {
                try self.insts.append(self.allocator, .{ .char = '\\' });
                return;
            }
            const esc = self.pattern[self.pos];
            self.pos += 1;
            switch (esc) {
                '1'...'9' => {
                    self.has_backref = true;
                    try self.insts.append(self.allocator, .{ .backref = esc - '0' });
                },
                'n' => try self.insts.append(self.allocator, .{ .char = '\n' }),
                't' => try self.insts.append(self.allocator, .{ .char = '\t' }),
                'r' => try self.insts.append(self.allocator, .{ .char = '\r' }),
                'd', 'D', 'w', 'W', 's', 'S' => {
                    var bs = bitsetEmpty();
                    switch (esc) {
                        'd', 'D' => addPosixClass(&bs, "digit"),
                        'w', 'W' => {
                            addPosixClass(&bs, "alnum");
                            bitsetSet(&bs, '_');
                        },
                        's', 'S' => addPosixClass(&bs, "space"),
                        else => unreachable,
                    }
                    if (esc == 'D' or esc == 'W' or esc == 'S') bitsetInvert(&bs);
                    const idx = self.classes.items.len;
                    try self.classes.append(self.allocator, bs);
                    try self.insts.append(self.allocator, .{ .class = idx });
                },
                else => try self.insts.append(self.allocator, .{ .char = esc }),
            }
            return;
        }

        self.pos += 1;
        try self.insts.append(self.allocator, .{ .char = ch });
    }

    fn parseGroup(self: *Compiler) CompileError!void {
        const group_id: ?u8 = if (self.next_group < max_groups) blk: {
            const g = self.next_group;
            self.next_group += 1;
            break :blk g;
        } else null;

        if (group_id) |g| try self.insts.append(self.allocator, .{ .save = g * 2 });
        try self.parseAlt();
        if (!self.isGroupClose()) return error.UnmatchedParen;
        self.pos += if (self.opts.extended) 1 else 2;
        if (group_id) |g| try self.insts.append(self.allocator, .{ .save = g * 2 + 1 });
        self.at_expr_start = false;
    }

    fn parseBracket(self: *Compiler) CompileError!void {
        self.pos += 1; // skip '['
        var bs = bitsetEmpty();
        var negate = false;

        if (self.pos < self.pattern.len and self.pattern[self.pos] == '^') {
            negate = true;
            self.pos += 1;
        }

        var first = true;
        while (self.pos < self.pattern.len) {
            if (!first and self.pattern[self.pos] == ']') {
                self.pos += 1;
                if (negate) bitsetInvert(&bs);
                const idx = self.classes.items.len;
                try self.classes.append(self.allocator, bs);
                try self.insts.append(self.allocator, .{ .class = idx });
                return;
            }
            first = false;

            // POSIX class [:name:] (cannot start a range)
            if (self.pattern[self.pos] == '[' and self.pos + 1 < self.pattern.len and self.pattern[self.pos + 1] == ':') {
                if (std.mem.indexOfPos(u8, self.pattern, self.pos + 2, ":]")) |end| {
                    addPosixClass(&bs, self.pattern[self.pos + 2 .. end]);
                    self.pos = end + 2;
                    continue;
                }
            }

            const start_ch = self.pattern[self.pos];
            self.pos += 1;

            if (self.pos + 1 < self.pattern.len and self.pattern[self.pos] == '-' and self.pattern[self.pos + 1] != ']') {
                self.pos += 1; // skip '-'
                const end_ch = self.pattern[self.pos];
                self.pos += 1;
                if (start_ch <= end_ch) {
                    var c: usize = start_ch;
                    while (c <= end_ch) : (c += 1) {
                        bitsetSet(&bs, @intCast(c));
                    }
                }
            } else {
                bitsetSet(&bs, start_ch);
            }
        }
        return error.UnmatchedBracket;
    }
};

fn addPosixClass(bs: *BitSet256, name: []const u8) void {
    if (std.mem.eql(u8, name, "lower")) {
        for ('a'..'z' + 1) |c| bitsetSet(bs, @intCast(c));
    } else if (std.mem.eql(u8, name, "upper")) {
        for ('A'..'Z' + 1) |c| bitsetSet(bs, @intCast(c));
    } else if (std.mem.eql(u8, name, "digit")) {
        for ('0'..'9' + 1) |c| bitsetSet(bs, @intCast(c));
    } else if (std.mem.eql(u8, name, "alpha")) {
        for ('A'..'Z' + 1) |c| bitsetSet(bs, @intCast(c));
        for ('a'..'z' + 1) |c| bitsetSet(bs, @intCast(c));
    } else if (std.mem.eql(u8, name, "alnum")) {
        for ('0'..'9' + 1) |c| bitsetSet(bs, @intCast(c));
        for ('A'..'Z' + 1) |c| bitsetSet(bs, @intCast(c));
        for ('a'..'z' + 1) |c| bitsetSet(bs, @intCast(c));
    } else if (std.mem.eql(u8, name, "space")) {
        for (" \t\n\r\x0b\x0c") |c| bitsetSet(bs, c);
    } else if (std.mem.eql(u8, name, "blank")) {
        bitsetSet(bs, ' ');
        bitsetSet(bs, '\t');
    } else if (std.mem.eql(u8, name, "xdigit")) {
        for ("0123456789ABCDEFabcdef") |c| bitsetSet(bs, c);
    } else if (std.mem.eql(u8, name, "punct")) {
        for (33..127) |c| {
            if (!std.ascii.isAlphanumeric(@intCast(c))) bitsetSet(bs, @intCast(c));
        }
    } else if (std.mem.eql(u8, name, "print")) {
        for (32..127) |c| bitsetSet(bs, @intCast(c));
    } else if (std.mem.eql(u8, name, "graph")) {
        for (33..127) |c| bitsetSet(bs, @intCast(c));
    }
}

test "Regex supports ERE, BRE, backrefs, brackets, ^/$ rules, and POSIX leftmost-longest" {
    const gpa = std.testing.allocator;

    // Backreference in BRE
    {
        var re = try Regex.compile(gpa, "\\([a-z]\\)\\1", .{ .extended = false });
        defer re.deinit(gpa);
        const m = (try re.find(gpa, "abccde")).?;
        try std.testing.expectEqualStrings("cc", "abccde"[m.start..m.end]);
        try std.testing.expectEqual(@as(?Match, null), try re.find(gpa, "abcdef"));
    }

    // POSIX leftmost-longest: (a|ab) on "ab" MUST match "ab", not "a"
    {
        var re = try Regex.compile(gpa, "a|ab", .{ .extended = true });
        defer re.deinit(gpa);
        const m = (try re.find(gpa, "ab")).?;
        try std.testing.expectEqualStrings("ab", "ab"[m.start..m.end]);
    }

    // BRE literal ^ and $ inside expression
    {
        var re = try Regex.compile(gpa, "a^b$c", .{ .extended = false });
        defer re.deinit(gpa);
        try std.testing.expect(try re.isMatch(gpa, "a^b$c"));
        try std.testing.expect(!try re.isMatch(gpa, "abc"));
    }

    // Bracket edge cases: []a], [^]a], [[:alpha:]-]
    {
        var re1 = try Regex.compile(gpa, "[]a]", .{ .extended = false });
        defer re1.deinit(gpa);
        try std.testing.expect(try re1.isMatch(gpa, "]"));
        try std.testing.expect(try re1.isMatch(gpa, "a"));
        try std.testing.expect(!try re1.isMatch(gpa, "b"));

        var re2 = try Regex.compile(gpa, "[^]a]", .{ .extended = false });
        defer re2.deinit(gpa);
        try std.testing.expect(!try re2.isMatch(gpa, "]"));
        try std.testing.expect(!try re2.isMatch(gpa, "a"));
        try std.testing.expect(try re2.isMatch(gpa, "b"));

        var re3 = try Regex.compile(gpa, "^[[:alpha:]-]+$", .{ .extended = true });
        defer re3.deinit(gpa);
        try std.testing.expect(try re3.isMatch(gpa, "foo-bar"));
        try std.testing.expect(!try re3.isMatch(gpa, "foo1"));
    }
}
