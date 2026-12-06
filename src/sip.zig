//! SIP message parsing/building, digest authentication and URI handling.

const std = @import("std");
const util = @import("util.zig");

pub const Method = enum {
    invite,
    ack,
    bye,
    cancel,
    register,
    options,
    message,
    info,
    update,
    prack,
    refer,
    notify,
    unknown,

    pub fn text(self: Method) []const u8 {
        return switch (self) {
            .invite => "INVITE",
            .ack => "ACK",
            .bye => "BYE",
            .cancel => "CANCEL",
            .register => "REGISTER",
            .options => "OPTIONS",
            .message => "MESSAGE",
            .info => "INFO",
            .update => "UPDATE",
            .prack => "PRACK",
            .refer => "REFER",
            .notify => "NOTIFY",
            .unknown => "UNKNOWN",
        };
    }

    pub fn fromText(s: []const u8) Method {
        inline for (@typeInfo(Method).@"enum".fields) |field| {
            if (field.value == @intFromEnum(Method.unknown)) continue;
            if (std.ascii.eqlIgnoreCase(s, field.name)) return @enumFromInt(field.value);
        }
        return .unknown;
    }

    pub fn isDialogRequest(self: Method) bool {
        return switch (self) {
            .invite, .ack, .bye, .cancel, .info, .update, .message, .options, .notify, .refer => true,
            else => false,
        };
    }
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const Message = struct {
    allocator: std.mem.Allocator,
    raw: []const u8,
    owned_raw: []u8,
    is_request: bool,
    method: Method,
    uri: []const u8 = "",
    status: u16 = 0,
    reason: []const u8 = "",
    headers: []Header,
    body: []const u8,

    pub fn deinit(self: *Message) void {
        self.allocator.free(self.headers);
        self.allocator.free(self.owned_raw);
        self.* = undefined;
    }

    pub fn get(self: *const Message, name: []const u8) ?[]const u8 {
        const canon = canonicalName(name);
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(canon, h.name)) return h.value;
        }
        return null;
    }

    pub fn getParam(self: *const Message, name: []const u8, param: []const u8) ?[]const u8 {
        const value = self.get(name) orelse return null;
        return headerParam(value, param);
    }

    pub fn getCSeq(self: *const Message) ?struct { number: u32, method: Method } {
        const value = self.get("cseq") orelse return null;
        var it = std.mem.tokenizeScalar(u8, value, ' ');
        const num = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
        const method = if (it.next()) |m| Method.fromText(m) else .unknown;
        return .{ .number = num, .method = method };
    }

    pub fn contentType(self: *const Message) []const u8 {
        return self.get("content-type") orelse "";
    }

    pub fn isSdp(self: *const Message) bool {
        return std.ascii.indexOfIgnoreCase(self.contentType(), "application/sdp") != null;
    }

    pub fn isResponseTo(self: *const Message, method: Method, cseq: u32) bool {
        if (self.is_request) return false;
        const cs = self.getCSeq() orelse return false;
        return cs.number == cseq and cs.method == method;
    }

    /// Extract the numeric part of a `To`/`From` header (SIP URI user).
    pub fn addressUser(self: *const Message, header: []const u8) ?[]const u8 {
        const value = self.get(header) orelse return null;
        const open = std.mem.indexOfScalar(u8, value, '<');
        const end = if (open) |o| (std.mem.indexOfScalarPos(u8, value, o, '>') orelse return null) else value.len;
        const uri_start = if (open) |o| o + 1 else 0;
        const uri = std.mem.trim(u8, value[uri_start..end], " \t");
        if (std.mem.indexOfScalar(u8, uri, ':')) |colon| {
            var rest = uri[colon + 1 ..];
            if (std.mem.indexOfScalar(u8, rest, ';')) |semi| rest = rest[0..semi];
            if (std.mem.indexOfScalar(u8, rest, '@')) |at| return rest[0..at];
            return rest;
        }
        return uri;
    }

    pub fn addressUri(self: *const Message, header: []const u8) ?[]const u8 {
        const value = self.get(header) orelse return null;
        if (std.mem.indexOfScalar(u8, value, '<')) |open| {
            const close = std.mem.indexOfScalarPos(u8, value, open, '>') orelse return null;
            return std.mem.trim(u8, value[open + 1 .. close], " \t");
        }
        // No angle brackets: take up to the first ';' or end.
        const end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
        return std.mem.trim(u8, value[0..end], " \t");
    }
};

/// Map compact header names (RFC 3261 7.3.3) to their long forms.
fn canonicalName(name: []const u8) []const u8 {
    if (name.len != 1) return name;
    return switch (name[0]) {
        'i' => "call-id",
        'm' => "contact",
        'e' => "content-encoding",
        'l' => "content-length",
        'c' => "content-type",
        'f' => "from",
        't' => "to",
        'v' => "via",
        'k' => "supported",
        's' => "subject",
        else => name,
    };
}

fn findBodyStart(raw: []const u8) ?usize {
    if (std.mem.indexOf(u8, raw, "\r\n\r\n")) |i| return i + 4;
    if (std.mem.indexOf(u8, raw, "\n\n")) |i| return i + 2;
    return null;
}

/// Parse a datagram or stream payload into a SIP message. Copies the raw bytes.
pub fn parse(allocator: std.mem.Allocator, raw_input: []const u8) !Message {
    // Only NUL padding is stripped: a body may legitimately end with CRLF.
    const raw = std.mem.trimRight(u8, raw_input, "\x00");
    var msg = Message{
        .allocator = allocator,
        .raw = undefined,
        .owned_raw = try allocator.dupe(u8, raw),
        .is_request = false,
        .method = .unknown,
        .headers = undefined,
        .body = "",
    };
    errdefer allocator.free(msg.owned_raw);

    const full = msg.owned_raw;
    const body_start = findBodyStart(full);
    const head_end = if (body_start) |b| b else full.len;

    var lines = std.mem.splitScalar(u8, full[0..head_end], '\n');
    const start_line = std.mem.trimRight(u8, lines.next() orelse return error.InvalidMessage, "\r");
    if (start_line.len == 0) return error.InvalidMessage;

    if (std.mem.startsWith(u8, start_line, "SIP/2.0")) {
        msg.is_request = false;
        var it = std.mem.tokenizeScalar(u8, start_line[7..], ' ');
        const code = it.next() orelse return error.InvalidMessage;
        msg.status = std.fmt.parseInt(u16, code, 10) catch return error.InvalidMessage;
        msg.reason = it.rest();
    } else {
        msg.is_request = true;
        var it = std.mem.tokenizeScalar(u8, start_line, ' ');
        const method_text = it.next() orelse return error.InvalidMessage;
        msg.method = Method.fromText(method_text);
        if (msg.method == .unknown) return error.InvalidMessage;
        msg.uri = it.next() orelse return error.InvalidMessage;
        const version = it.next() orelse return error.InvalidMessage;
        if (!std.mem.startsWith(u8, version, "SIP/2.0")) return error.InvalidMessage;
    }

    var headers = std.ArrayList(Header).init(allocator);
    errdefer headers.deinit();
    while (lines.next()) |raw_line| {
        const line = std.mem.trimRight(u8, raw_line, "\r");
        if (line.len == 0) continue;
        if (line[0] == ' ' or line[0] == '\t') continue; // folded header, unsupported
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        try headers.append(.{
            .name = std.mem.trim(u8, line[0..colon], " \t"),
            .value = std.mem.trim(u8, line[colon + 1 ..], " \t"),
        });
    }
    msg.headers = try headers.toOwnedSlice();

    // Body: honour Content-Length when present, otherwise the remainder.
    msg.body = "";
    if (body_start) |b| {
        var body = full[b..];
        if (msg.get("content-length")) |len_text| {
            if (std.fmt.parseInt(usize, std.mem.trim(u8, len_text, " \t"), 10)) |len| {
                if (len <= body.len) body = body[0..len];
            } else |_| {}
        }
        msg.body = body;
    }

    msg.raw = full;
    return msg;
}

pub fn deinitMessage(allocator: std.mem.Allocator, msg: *Message) void {
    msg.deinit();
    _ = allocator;
}

/// Extract a `;name=value` parameter from a header value.
pub fn headerParam(value: []const u8, param: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, value, ';');
    _ = it.next();
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const name = std.mem.trim(u8, trimmed[0..eq], " \t");
        if (!std.ascii.eqlIgnoreCase(name, param)) continue;
        var v = std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
        if (v.len >= 2 and v[0] == '"' and v[v.len - 1] == '"') v = v[1 .. v.len - 1];
        return v;
    }
    return null;
}

// --- Message building -------------------------------------------------------

pub const Builder = struct {
    buf: std.ArrayList(u8),
    has_body: bool = false,

    pub fn init(allocator: std.mem.Allocator) Builder {
        return .{ .buf = std.ArrayList(u8).init(allocator) };
    }

    pub fn deinit(self: *Builder) void {
        self.buf.deinit();
    }

    pub fn startRequest(self: *Builder, method: Method, uri: []const u8) !void {
        try self.buf.writer().print("{s} {s} SIP/2.0\r\n", .{ method.text(), uri });
    }

    pub fn startResponse(self: *Builder, status: u16, reason: []const u8) !void {
        try self.buf.writer().print("SIP/2.0 {d} {s}\r\n", .{ status, reason });
    }

    pub fn header(self: *Builder, name: []const u8, value: []const u8) !void {
        try self.buf.writer().print("{s}: {s}\r\n", .{ name, value });
    }

    pub fn headerFmt(self: *Builder, name: []const u8, comptime fmt: []const u8, args: anytype) !void {
        const w = self.buf.writer();
        try w.print("{s}: ", .{name});
        try w.print(fmt, args);
        try w.writeAll("\r\n");
    }

    pub fn body(self: *Builder, content_type: []const u8, data: []const u8) !void {
        try self.header("Content-Type", content_type);
        try self.headerFmt("Content-Length", "{d}", .{data.len});
        try self.buf.appendSlice("\r\n");
        try self.buf.appendSlice(data);
        self.has_body = true;
    }

    /// Finish the message, terminating the header block when there is no body.
    pub fn finish(self: *Builder) ![]u8 {
        if (!self.has_body) {
            if (!std.mem.endsWith(u8, self.buf.items, "\r\n")) try self.buf.appendSlice("\r\n");
            try self.buf.appendSlice("\r\n");
        }
        return self.buf.toOwnedSlice();
    }
};

// --- URIs -------------------------------------------------------------------

pub const Uri = struct {
    scheme: []const u8 = "sip",
    user: ?[]const u8 = null,
    host: []const u8 = "",
    port: ?u16 = null,
    params: []const u8 = "",
    raw: []const u8 = "",

    pub fn userOrDefault(self: Uri, default: []const u8) []const u8 {
        return self.user orelse default;
    }
};

/// Parse `sip:user@host:port;params`, `sips:...`, `tel:+123` or a bare number.
pub fn parseUri(input: []const u8) !Uri {
    var raw = std.mem.trim(u8, input, " \t\r\n");
    if (raw.len > 1 and raw[0] == '<' and raw[raw.len - 1] == '>') raw = raw[1 .. raw.len - 1];
    if (raw.len == 0) return error.InvalidUri;

    var uri = Uri{ .raw = raw };
    const colon = std.mem.indexOfScalar(u8, raw, ':');
    var rest = raw;
    if (colon) |c| {
        const maybe_scheme = raw[0..c];
        if (std.ascii.eqlIgnoreCase(maybe_scheme, "sip") or std.ascii.eqlIgnoreCase(maybe_scheme, "sips") or std.ascii.eqlIgnoreCase(maybe_scheme, "tel")) {
            uri.scheme = maybe_scheme;
            rest = raw[c + 1 ..];
        }
    }
    if (std.mem.eql(u8, uri.scheme, "tel")) {
        uri.user = rest;
        uri.host = "";
        return uri;
    }

    if (std.mem.indexOfScalar(u8, rest, ';')) |semi| {
        uri.params = rest[semi + 1 ..];
        rest = rest[0..semi];
    }
    // Drop URI headers (?subject=...)
    if (std.mem.indexOfScalar(u8, rest, '?')) |q| rest = rest[0..q];

    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |at| {
        uri.user = rest[0..at];
        rest = rest[at + 1 ..];
    }
    if (rest.len == 0) return error.InvalidUri;
    if (rest[0] == '[') { // IPv6 literal
        const close = std.mem.indexOfScalar(u8, rest, ']') orelse return error.InvalidUri;
        uri.host = rest[1..close];
        if (rest.len > close + 2 and rest[close + 1] == ':') {
            uri.port = std.fmt.parseInt(u16, rest[close + 2 ..], 10) catch null;
        }
    } else if (std.mem.lastIndexOfScalar(u8, rest, ':')) |pc| {
        uri.host = rest[0..pc];
        uri.port = std.fmt.parseInt(u16, rest[pc + 1 ..], 10) catch null;
    } else {
        uri.host = rest;
    }
    return uri;
}

pub fn formatUri(allocator: std.mem.Allocator, user: []const u8, host: []const u8) ![]u8 {
    if (user.len == 0) return std.fmt.allocPrint(allocator, "sip:{s}", .{host});
    return std.fmt.allocPrint(allocator, "sip:{s}@{s}", .{ user, host });
}

// --- Authentication ---------------------------------------------------------

pub const AuthChallenge = struct {
    realm: []const u8,
    nonce: []const u8,
    opaque_value: ?[]const u8 = null,
    algorithm: []const u8 = "MD5",
    qop: ?[]const u8 = null,
    stale: bool = false,
    proxy: bool = false,
};

fn unquote(v: []const u8) []const u8 {
    var s = std.mem.trim(u8, v, " \t");
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') s = s[1 .. s.len - 1];
    return s;
}

/// Parse a `WWW-Authenticate: Digest ...` or `Proxy-Authenticate: Digest ...` value.
pub fn parseChallenge(value: []const u8, proxy: bool) ?AuthChallenge {
    var rest = std.mem.trim(u8, value, " \t");
    if (rest.len >= 6 and std.ascii.eqlIgnoreCase(rest[0..6], "Digest")) {
        rest = std.mem.trim(u8, rest[6..], " \t,");
    } else return null;

    var chal = AuthChallenge{ .realm = "", .nonce = "", .proxy = proxy };
    var have_nonce = false;

    var it = std.mem.splitScalar(u8, rest, ',');
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const name = std.mem.trim(u8, trimmed[0..eq], " \t");
        const val = unquote(trimmed[eq + 1 ..]);

        if (std.ascii.eqlIgnoreCase(name, "realm")) {
            chal.realm = val;
        } else if (std.ascii.eqlIgnoreCase(name, "nonce")) {
            chal.nonce = val;
            have_nonce = true;
        } else if (std.ascii.eqlIgnoreCase(name, "opaque")) {
            chal.opaque_value = val;
        } else if (std.ascii.eqlIgnoreCase(name, "algorithm")) {
            chal.algorithm = val;
        } else if (std.ascii.eqlIgnoreCase(name, "qop")) {
            if (std.ascii.indexOfIgnoreCase(val, "auth") != null) chal.qop = "auth";
        } else if (std.ascii.eqlIgnoreCase(name, "stale")) {
            chal.stale = std.ascii.eqlIgnoreCase(val, "true");
        }
    }
    if (!have_nonce) return null;
    return chal;
}

pub const Credentials = struct {
    username: []const u8,
    password: []const u8,
};

fn md5Hex(out: *[32]u8, data: []const u8) void {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(data, &digest, .{});
    _ = std.fmt.bufPrint(out, "{s}", .{std.fmt.fmtSliceHexLower(&digest)}) catch unreachable;
}

/// Compute the RFC 2617 digest response hex string.
pub fn digestResponse(
    allocator: std.mem.Allocator,
    chal: AuthChallenge,
    creds: Credentials,
    method: []const u8,
    uri: []const u8,
    nc: []const u8,
    cnonce: []const u8,
) ![]u8 {
    var ha1_buf: [64]u8 = undefined;
    const ha1_input = try std.fmt.allocPrint(allocator, "{s}:{s}:{s}", .{ creds.username, chal.realm, creds.password });
    defer allocator.free(ha1_input);
    const ha1_input_used = if (std.ascii.eqlIgnoreCase(chal.algorithm, "MD5-sess"))
        blk: {
            var ha1_raw: [32]u8 = undefined;
            md5Hex(&ha1_raw, ha1_input);
            break :blk try std.fmt.allocPrint(allocator, "{s}:{s}:{s}", .{ ha1_raw, chal.nonce, cnonce });
        }
    else
        try allocator.dupe(u8, ha1_input);
    defer allocator.free(ha1_input_used);

    var ha1: [32]u8 = undefined;
    md5Hex(&ha1, ha1_input_used);
    _ = &ha1_buf;

    const ha2_input = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ method, uri });
    defer allocator.free(ha2_input);
    var ha2: [32]u8 = undefined;
    md5Hex(&ha2, ha2_input);

    const response_input = if (chal.qop) |qop|
        try std.fmt.allocPrint(allocator, "{s}:{s}:{s}:{s}:{s}:{s}", .{ ha1, chal.nonce, nc, cnonce, qop, ha2 })
    else
        try std.fmt.allocPrint(allocator, "{s}:{s}:{s}", .{ ha1, chal.nonce, ha2 });
    defer allocator.free(response_input);

    const out = try allocator.alloc(u8, 32);
    md5Hex(out[0..32], response_input);
    return out;
}

/// Build an `Authorization`/`Proxy-Authorization` header value.
pub fn buildAuthorization(
    allocator: std.mem.Allocator,
    chal: AuthChallenge,
    creds: Credentials,
    method: Method,
    uri: []const u8,
    nonce_count: u32,
) ![]u8 {
    var cnonce_buf: [16]u8 = undefined;
    const cnonce = try util.randomHex(allocator, 8);
    defer allocator.free(cnonce);
    _ = &cnonce_buf;

    var nc_buf: [8]u8 = undefined;
    const nc = std.fmt.bufPrint(&nc_buf, "{x:0>8}", .{nonce_count}) catch "00000001";

    const response = try digestResponse(allocator, chal, creds, method.text(), uri, nc, cnonce);
    defer allocator.free(response);

    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const w = out.writer();

    try w.print(
        "Digest username=\"{s}\", realm=\"{s}\", nonce=\"{s}\", uri=\"{s}\", response=\"{s}\", algorithm={s}",
        .{ creds.username, chal.realm, chal.nonce, uri, response, chal.algorithm },
    );
    if (chal.qop != null) {
        try w.print(", qop=auth, nc={s}, cnonce=\"{s}\"", .{ nc, cnonce });
    }
    if (chal.opaque_value) |opaq| {
        try w.print(", opaque=\"{s}\"", .{opaq});
    }
    return out.toOwnedSlice();
}

/// Header name to attach an auth response to.
pub fn authHeaderName(chal: AuthChallenge) []const u8 {
    return if (chal.proxy) "Proxy-Authorization" else "Authorization";
}

pub fn challengeHeaderName(proxy: bool) []const u8 {
    return if (proxy) "Proxy-Authenticate" else "WWW-Authenticate";
}

pub fn newBranch(allocator: std.mem.Allocator) ![]u8 {
    const rand = try util.randomHex(allocator, 6);
    defer allocator.free(rand);
    return std.fmt.allocPrint(allocator, "z9hG4bK{s}", .{rand});
}

pub fn newTag(allocator: std.mem.Allocator) ![]u8 {
    return util.randomHex(allocator, 5);
}

pub fn newCallId(allocator: std.mem.Allocator, host: []const u8) ![]u8 {
    const rand = try util.randomHex(allocator, 10);
    defer allocator.free(rand);
    return std.fmt.allocPrint(allocator, "{s}@{s}", .{ rand, host });
}

// --- Tests ------------------------------------------------------------------

test "parse request" {
    const raw =
        "INVITE sip:bob@biloxi.com SIP/2.0\r\n" ++
        "Via: SIP/2.0/UDP 10.0.0.1:5060;branch=z9hG4bK776asdhds\r\n" ++
        "From: \"Alice\" <sip:alice@atlanta.com>;tag=1928301774\r\n" ++
        "To: <sip:bob@biloxi.com>\r\n" ++
        "Call-ID: a84b4c76e66710\r\n" ++
        "CSeq: 314159 INVITE\r\n" ++
        "Content-Type: application/sdp\r\n" ++
        "Content-Length: 5\r\n" ++
        "\r\n" ++
        "v=0\r\n";

    var msg = try parse(std.testing.allocator, raw);
    defer msg.deinit();

    try std.testing.expect(msg.is_request);
    try std.testing.expectEqual(Method.invite, msg.method);
    try std.testing.expectEqualStrings("sip:bob@biloxi.com", msg.uri);
    try std.testing.expectEqualStrings("sip:alice@atlanta.com", msg.addressUri("from").?);
    try std.testing.expectEqualStrings("alice", msg.addressUser("from").?);
    try std.testing.expectEqualStrings("a84b4c76e66710", msg.get("call-id").?);
    try std.testing.expectEqualStrings("v=0\r\n", msg.body);
    try std.testing.expect(msg.isSdp());
    try std.testing.expectEqual(@as(u32, 314159), msg.getCSeq().?.number);
}

test "parse response" {
    const raw =
        "SIP/2.0 401 Unauthorized\r\n" ++
        "Via: SIP/2.0/UDP 10.0.0.1:5060;branch=z9hG4bK1\r\n" ++
        "Call-ID: abc\r\n" ++
        "CSeq: 1 REGISTER\r\n" ++
        "WWW-Authenticate: Digest realm=\"pbx.example.com\", nonce=\"abcdef\", qop=\"auth\", algorithm=MD5\r\n" ++
        "Content-Length: 0\r\n" ++
        "\r\n";

    var msg = try parse(std.testing.allocator, raw);
    defer msg.deinit();

    try std.testing.expect(!msg.is_request);
    try std.testing.expectEqual(@as(u16, 401), msg.status);
    try std.testing.expectEqualStrings("Unauthorized", msg.reason);
    try std.testing.expect(msg.isResponseTo(.register, 1));
    try std.testing.expect(!msg.isResponseTo(.invite, 1));

    const chal = parseChallenge(msg.get("www-authenticate").?, false).?;
    try std.testing.expectEqualStrings("pbx.example.com", chal.realm);
    try std.testing.expectEqualStrings("abcdef", chal.nonce);
    try std.testing.expectEqualStrings("auth", chal.qop.?);
}

test "rfc 2617 digest vector" {
    const chal = AuthChallenge{
        .realm = "testrealm@host.com",
        .nonce = "dcd98b7102dd2f0e8b11d0f600bfb0c093",
        .qop = "auth",
    };
    const creds = Credentials{ .username = "Mufasa", .password = "Circle Of Life" };
    const response = try digestResponse(std.testing.allocator, chal, creds, "GET", "/dir/index.html", "00000001", "0a4f113b");
    defer std.testing.allocator.free(response);
    try std.testing.expectEqualStrings("6629fae49393a05397450978507c4ef1", response);
}

test "digest authorization header shape" {
    const chal = AuthChallenge{ .realm = "pbx", .nonce = "n0nce", .qop = "auth", .opaque_value = "op" };
    const header = try buildAuthorization(std.testing.allocator, chal, .{ .username = "1001", .password = "secret" }, .register, "sip:pbx.example.com", 1);
    defer std.testing.allocator.free(header);
    try std.testing.expect(std.mem.startsWith(u8, header, "Digest username=\"1001\""));
    try std.testing.expect(std.mem.indexOf(u8, header, "qop=auth") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "nc=00000001") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "opaque=\"op\"") != null);
}

test "uri parsing" {
    const a = try parseUri("sip:1001@pbx.example.com:5060;transport=udp");
    try std.testing.expectEqualStrings("1001", a.user.?);
    try std.testing.expectEqualStrings("pbx.example.com", a.host);
    try std.testing.expectEqual(@as(?u16, 5060), a.port);

    const b = try parseUri("+15551234567");
    try std.testing.expectEqual(@as(?[]const u8, null), b.user);
    try std.testing.expectEqualStrings("+15551234567", b.host);

    const c = try parseUri("<sip:bob@biloxi.com>");
    try std.testing.expectEqualStrings("bob", c.user.?);
    try std.testing.expectEqualStrings("biloxi.com", c.host);
}

test "builder round trip" {
    var b = Builder.init(std.testing.allocator);
    defer b.deinit();
    try b.startRequest(.register, "sip:pbx.example.com");
    try b.header("Via", "SIP/2.0/UDP 10.0.0.1:5060;branch=z9hG4bK1");
    try b.header("From", "<sip:1001@pbx.example.com>;tag=abc");
    try b.header("To", "<sip:1001@pbx.example.com>");
    try b.header("Call-ID", "call1");
    try b.header("CSeq", "1 REGISTER");
    try b.header("Contact", "<sip:1001@10.0.0.1:5060>");
    try b.body("application/sdp", "v=0\r\n");

    const raw = try b.finish();
    defer std.testing.allocator.free(raw);

    var msg = try parse(std.testing.allocator, raw);
    defer msg.deinit();
    try std.testing.expectEqual(Method.register, msg.method);
    try std.testing.expectEqual(@as(u32, 1), msg.getCSeq().?.number);
    try std.testing.expectEqualStrings("v=0\r\n", msg.body);
    try std.testing.expect(std.mem.endsWith(u8, raw, "v=0\r\n"));
}

test "header params" {
    const value = "<sip:1001@1.2.3.4:5060>;tag=xyz;expires=60";
    try std.testing.expectEqualStrings("xyz", headerParam(value, "tag").?);
    try std.testing.expectEqualStrings("60", headerParam(value, "expires").?);
    try std.testing.expectEqual(@as(?[]const u8, null), headerParam(value, "missing"));
}
