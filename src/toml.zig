//! A small TOML subset parser: tables, basic/literal strings, integers,
//! floats, booleans and arrays. Enough for a dialer config file, no more.

const std = @import("std");

pub const Value = union(enum) {
    string: []const u8,
    integer: i64,
    float: f64,
    boolean: bool,
    array: []Value,
};

pub const Table = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMap(Value),

    pub fn init(allocator: std.mem.Allocator) Table {
        return .{ .allocator = allocator, .map = std.StringHashMap(Value).init(allocator) };
    }

    pub fn deinit(self: *Table) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            freeValue(self.allocator, entry.value_ptr.*);
        }
        self.map.deinit();
    }

    pub fn get(self: *const Table, key: []const u8) ?Value {
        return self.map.get(key);
    }

    pub fn getString(self: *const Table, key: []const u8, default: []const u8) []const u8 {
        const v = self.map.get(key) orelse return default;
        return switch (v) {
            .string => |s| s,
            else => default,
        };
    }

    pub fn getInt(self: *const Table, key: []const u8, default: i64) i64 {
        const v = self.map.get(key) orelse return default;
        return switch (v) {
            .integer => |i| i,
            else => default,
        };
    }

    pub fn getBool(self: *const Table, key: []const u8, default: bool) bool {
        const v = self.map.get(key) orelse return default;
        return switch (v) {
            .boolean => |b| b,
            else => default,
        };
    }

    pub fn getFloat(self: *const Table, key: []const u8, default: f64) f64 {
        const v = self.map.get(key) orelse return default;
        return switch (v) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => default,
        };
    }

    pub fn count(self: *const Table) usize {
        return self.map.count();
    }
};

fn freeValue(allocator: std.mem.Allocator, value: Value) void {
    switch (value) {
        .string => |s| allocator.free(s),
        .array => |items| {
            for (items) |item| freeValue(allocator, item);
            allocator.free(items);
        },
        else => {},
    }
}

pub const ParseError = error{
    OutOfMemory,
    InvalidLine,
    UnterminatedString,
    InvalidValue,
    DuplicateKey,
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn trimComment(line: []const u8) []const u8 {
    var in_basic = false;
    var in_literal = false;
    var escaped = false;
    for (line, 0..) |c, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (c == '\\' and in_basic) {
            escaped = true;
            continue;
        }
        if (c == '"' and !in_literal) in_basic = !in_basic;
        if (c == '\'' and !in_basic) in_literal = !in_literal;
        if (c == '#' and !in_basic and !in_literal) return line[0..i];
    }
    return line;
}

fn parseBasicString(allocator: std.mem.Allocator, text: []const u8, index: *usize) ParseError![]const u8 {
    // text[*index] == '"'
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    var i = index.* + 1;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '"') {
            index.* = i + 1;
            return out.toOwnedSlice();
        }
        if (c == '\\') {
            i += 1;
            if (i >= text.len) return error.UnterminatedString;
            const esc = text[i];
            switch (esc) {
                'n' => try out.append('\n'),
                't' => try out.append('\t'),
                'r' => try out.append('\r'),
                '"' => try out.append('"'),
                '\\' => try out.append('\\'),
                'u' => {
                    if (i + 4 >= text.len) return error.UnterminatedString;
                    const hex = text[i + 1 .. i + 5];
                    const code = std.fmt.parseInt(u21, hex, 16) catch return error.InvalidValue;
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(code, &buf) catch return error.InvalidValue;
                    try out.appendSlice(buf[0..n]);
                    i += 4;
                },
                else => return error.InvalidValue,
            }
            continue;
        }
        try out.append(c);
    }
    return error.UnterminatedString;
}

fn parseLiteralString(allocator: std.mem.Allocator, text: []const u8, index: *usize) ParseError![]const u8 {
    const start = index.* + 1;
    const end = std.mem.indexOfScalarPos(u8, text, start, '\'') orelse return error.UnterminatedString;
    index.* = end + 1;
    return allocator.dupe(u8, text[start..end]);
}

fn skipSpace(text: []const u8, index: *usize) void {
    while (index.* < text.len and isSpace(text[index.*])) index.* += 1;
}

fn parseValue(allocator: std.mem.Allocator, text: []const u8, index: *usize) ParseError!Value {
    skipSpace(text, index);
    if (index.* >= text.len) return error.InvalidValue;

    const c = text[index.*];
    if (c == '"') return .{ .string = try parseBasicString(allocator, text, index) };
    if (c == '\'') return .{ .string = try parseLiteralString(allocator, text, index) };

    if (c == '[') {
        index.* += 1;
        var items = std.ArrayList(Value).init(allocator);
        errdefer {
            for (items.items) |item| freeValue(allocator, item);
            items.deinit();
        }
        while (true) {
            skipSpace(text, index);
            while (index.* < text.len and (text[index.*] == ',' or text[index.*] == '\n')) {
                index.* += 1;
                skipSpace(text, index);
            }
            if (index.* >= text.len) return error.InvalidValue;
            if (text[index.*] == ']') {
                index.* += 1;
                return .{ .array = try items.toOwnedSlice() };
            }
            try items.append(try parseValue(allocator, text, index));
            skipSpace(text, index);
            if (index.* < text.len and text[index.*] == ',') index.* += 1;
        }
    }

    const start = index.*;
    while (index.* < text.len and text[index.*] != ',' and text[index.*] != '\n' and text[index.*] != ']' and !isSpace(text[index.*])) {
        index.* += 1;
    }
    const token = text[start..index.*];
    if (token.len == 0) return error.InvalidValue;

    if (std.mem.eql(u8, token, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, token, "false")) return .{ .boolean = false };

    const cleaned = blk: {
        var buf: [64]u8 = undefined;
        var n: usize = 0;
        for (token) |ch| {
            if (ch == '_') continue;
            if (n >= buf.len) break;
            buf[n] = ch;
            n += 1;
        }
        break :blk allocator.dupe(u8, buf[0..n]) catch return error.OutOfMemory;
    };
    defer allocator.free(cleaned);

    if (std.fmt.parseInt(i64, cleaned, 0)) |i| return .{ .integer = i } else |_| {}
    if (std.fmt.parseFloat(f64, cleaned)) |f| return .{ .float = f } else |_| {}
    return error.InvalidValue;
}

fn isBareKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn validateKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| {
        if (!isBareKeyChar(c)) return false;
    }
    return true;
}

/// Parse TOML text into a flat table keyed by dotted paths (e.g. `server.host`).
pub fn parse(allocator: std.mem.Allocator, text: []const u8) ParseError!Table {
    var table = Table.init(allocator);
    errdefer table.deinit();

    var prefix: []const u8 = "";
    var prefix_owned: ?[]u8 = null;
    defer if (prefix_owned) |p| allocator.free(p);

    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |raw_line| {
        var line = trimComment(raw_line);
        if (first) {
            first = false;
            if (std.mem.startsWith(u8, line, "\xEF\xBB\xBF")) line = line[3..];
        }
        line = std.mem.trim(u8, line, " \t\r");
        if (line.len == 0) continue;

        if (line[0] == '[') {
            const close = std.mem.indexOfScalar(u8, line, ']') orelse return error.InvalidLine;
            var name = std.mem.trim(u8, line[1..close], " \t");
            if (name.len > 0 and name[0] == '[') return error.InvalidLine; // array of tables unsupported
            name = std.mem.trim(u8, name, "\"'");
            if (!validateKey(name)) return error.InvalidLine;
            if (prefix_owned) |p| allocator.free(p);
            prefix_owned = try allocator.dupe(u8, name);
            prefix = prefix_owned.?;
            continue;
        }

        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidLine;
        var key = std.mem.trim(u8, line[0..eq], " \t");
        var key_quoted = false;
        if (key.len >= 2 and (key[0] == '"' or key[0] == '\'') and key[key.len - 1] == key[0]) {
            key = key[1 .. key.len - 1];
            key_quoted = true;
        }
        if (key.len == 0) return error.InvalidLine;
        if (!key_quoted and !validateKey(key)) return error.InvalidLine;

        var index: usize = eq + 1;
        const value = try parseValue(allocator, line, &index);
        errdefer freeValue(allocator, value);

        const full_key = if (prefix.len == 0)
            try allocator.dupe(u8, key)
        else
            try std.fmt.allocPrint(allocator, "{s}.{s}", .{ prefix, key });
        errdefer allocator.free(full_key);

        if (table.map.contains(full_key)) return error.DuplicateKey;
        try table.map.put(full_key, value);
    }

    return table;
}

test "parse simple config" {
    const text =
        \\# dialer
        \\name = "Desk Phone"   # trailing comment
        \\port = 5060
        \\enabled = true
        \\ratio = 0.5
        \\tags = ["a", "b"]
        \\
        \\[server]
        \\host = "pbx.example.com"  # inline
        \\"quoted key" = 'literal'
        \\
        \\[ai]
        \\base_url = "https://api.example.com/v1"
    ;
    var table = try parse(std.testing.allocator, text);
    defer table.deinit();

    try std.testing.expectEqualStrings("Desk Phone", table.getString("name", ""));
    try std.testing.expectEqual(@as(i64, 5060), table.getInt("port", 0));
    try std.testing.expect(table.getBool("enabled", false));
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), table.getFloat("ratio", 0), 0.0001);
    try std.testing.expectEqualStrings("pbx.example.com", table.getString("server.host", ""));
    try std.testing.expectEqualStrings("literal", table.getString("server.quoted key", ""));
    try std.testing.expectEqualStrings("https://api.example.com/v1", table.getString("ai.base_url", ""));

    const tags = table.get("tags").?.array;
    try std.testing.expectEqual(@as(usize, 2), tags.len);
    try std.testing.expectEqualStrings("b", tags[1].string);
}

test "duplicate key rejected" {
    try std.testing.expectError(error.DuplicateKey, parse(std.testing.allocator,
        \\a = 1
        \\a = 2
    ));
}

test "escapes" {
    var table = try parse(std.testing.allocator,
        \\p = "a\"b\\c"
        \\
    );
    defer table.deinit();
    try std.testing.expectEqualStrings("a\"b\\c", table.getString("p", ""));
}
