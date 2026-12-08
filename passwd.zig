const std = @import("std");

pub const UserEntry = struct {
    name: []const u8,
    uid: u32,
    gid: u32,
};

pub const GroupEntry = struct {
    name: []const u8,
    gid: u32,
    members: []const u8, // comma-separated usernames from /etc/group field 4
};

pub const IdCache = struct {
    arena: std.heap.ArenaAllocator,
    users: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    groups: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    user_entries: std.ArrayList(UserEntry) = .empty,
    group_entries: std.ArrayList(GroupEntry) = .empty,
    loaded: bool = false,

    pub fn init(gpa: std.mem.Allocator) IdCache {
        return .{
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
    }

    pub fn deinit(self: *IdCache) void {
        self.arena.deinit();
    }

    pub fn ensureLoaded(self: *IdCache, io: std.Io) void {
        if (self.loaded) return;
        self.loaded = true;
        const alloc = self.arena.allocator();
        if (readAbsolute(io, alloc, "/etc/passwd")) |data| {
            parsePasswd(alloc, data, &self.users, &self.user_entries);
        }
        if (readAbsolute(io, alloc, "/etc/group")) |data| {
            parseGroup(alloc, data, &self.groups, &self.group_entries);
        }
    }

    pub fn userName(self: *const IdCache, uid: u32, fallback_buf: []u8) []const u8 {
        if (self.users.get(uid)) |name| return name;
        return std.fmt.bufPrint(fallback_buf, "{d}", .{uid}) catch "?";
    }

    pub fn userNameExact(self: *const IdCache, uid: u32) ?[]const u8 {
        return self.users.get(uid);
    }

    pub fn groupName(self: *const IdCache, gid: u32, fallback_buf: []u8) []const u8 {
        if (self.groups.get(gid)) |name| return name;
        return std.fmt.bufPrint(fallback_buf, "{d}", .{gid}) catch "?";
    }

    pub fn groupNameExact(self: *const IdCache, gid: u32) ?[]const u8 {
        return self.groups.get(gid);
    }

    pub fn lookupUserByName(self: *const IdCache, name: []const u8) ?UserEntry {
        for (self.user_entries.items) |u| {
            if (std.mem.eql(u8, u.name, name)) return u;
        }
        return null;
    }

    /// Appends all group IDs where `username` is listed in /etc/group (excluding duplicates).
    pub fn collectSupplementaryGroups(
        self: *const IdCache,
        allocator: std.mem.Allocator,
        username: []const u8,
        primary_gid: u32,
        out: *std.ArrayList(u32),
    ) !void {
        try out.append(allocator, primary_gid);
        for (self.group_entries.items) |g| {
            if (g.members.len == 0) continue;
            var it = std.mem.splitScalar(u8, g.members, ',');
            while (it.next()) |member| {
                if (std.mem.eql(u8, member, username)) {
                    var exists = false;
                    for (out.items) |existing| {
                        if (existing == g.gid) {
                            exists = true;
                            break;
                        }
                    }
                    if (!exists) try out.append(allocator, g.gid);
                    break;
                }
            }
        }
    }
};

fn readAbsolute(io: std.Io, alloc: std.mem.Allocator, abs_path: []const u8) ?[]const u8 {
    var file = std.Io.Dir.openFileAbsolute(io, abs_path, .{}) catch return null;
    defer file.close(io);

    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var content: std.Io.Writer.Allocating = .init(alloc);
    _ = reader.interface.streamRemaining(&content.writer) catch return null;
    return content.written();
}

pub fn parsePasswd(
    alloc: std.mem.Allocator,
    data: []const u8,
    map: *std.AutoHashMapUnmanaged(u32, []const u8),
    entries: *std.ArrayList(UserEntry),
) void {
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0 or line[0] == '#') continue;

        var fields = std.mem.splitScalar(u8, line, ':');
        const name = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const uid_str = fields.next() orelse continue;
        const gid_str = fields.next() orelse continue;

        const uid = std.fmt.parseInt(u32, uid_str, 10) catch continue;
        const gid = std.fmt.parseInt(u32, gid_str, 10) catch continue;

        if (!map.contains(uid)) {
            map.put(alloc, uid, name) catch continue;
        }
        entries.append(alloc, .{ .name = name, .uid = uid, .gid = gid }) catch continue;
    }
}

pub fn parseGroup(
    alloc: std.mem.Allocator,
    data: []const u8,
    map: *std.AutoHashMapUnmanaged(u32, []const u8),
    entries: *std.ArrayList(GroupEntry),
) void {
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0 or line[0] == '#') continue;

        var fields = std.mem.splitScalar(u8, line, ':');
        const name = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const gid_str = fields.next() orelse continue;
        const members = fields.next() orelse "";

        const gid = std.fmt.parseInt(u32, gid_str, 10) catch continue;

        if (!map.contains(gid)) {
            map.put(alloc, gid, name) catch continue;
        }
        entries.append(alloc, .{ .name = name, .gid = gid, .members = members }) catch continue;
    }
}

test "parsePasswd and parseGroup parse standard /etc files" {
    const passwd_sample =
        \\# comment
        \\root:x:0:0:root:/root:/bin/sh
        \\pdlayer:x:1000:1000:User:/home/pdlayer:/bin/zsh
        \\
    ;
    const group_sample =
        \\root:x:0:
        \\wheel:x:10:root,pdlayer
        \\pdlayer:x:1000:
        \\
    ;

    var cache = IdCache.init(std.testing.allocator);
    defer cache.deinit();
    const alloc = cache.arena.allocator();

    parsePasswd(alloc, passwd_sample, &cache.users, &cache.user_entries);
    parseGroup(alloc, group_sample, &cache.groups, &cache.group_entries);

    try std.testing.expectEqualStrings("root", cache.userNameExact(0).?);
    try std.testing.expectEqualStrings("pdlayer", cache.userNameExact(1000).?);
    const u = cache.lookupUserByName("pdlayer").?;
    try std.testing.expectEqual(@as(u32, 1000), u.uid);

    var gids: std.ArrayList(u32) = .empty;
    defer gids.deinit(std.testing.allocator);
    try cache.collectSupplementaryGroups(std.testing.allocator, "pdlayer", 1000, &gids);
    try std.testing.expectEqualSlices(u32, &.{ 1000, 10 }, gids.items);
}
