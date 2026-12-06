//! Thin JSON-over-HTTP(S) helper used for the AI features.

const std = @import("std");
const util = @import("util.zig");

pub const Response = struct {
    status: u16,
    body: []u8,

    pub fn deinit(self: *Response, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
    }

    pub fn ok(self: *const Response) bool {
        return self.status >= 200 and self.status < 300;
    }
};

pub const Error = error{
    RequestFailed,
    OutOfMemory,
};

/// POST a JSON body and collect the response.
pub fn postJson(
    allocator: std.mem.Allocator,
    url: []const u8,
    bearer: ?[]const u8,
    payload: []const u8,
) !Response {
    var headers = std.ArrayList(std.http.Header).init(allocator);
    defer headers.deinit();
    try headers.append(.{ .name = "Content-Type", .value = "application/json" });
    try headers.append(.{ .name = "Accept", .value = "application/json" });
    if (bearer) |token| {
        const value = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token});
        defer allocator.free(value);
        try headers.append(.{ .name = "Authorization", .value = value });
    }
    return rawPost(allocator, url, headers.items, payload);
}

/// POST a multipart/form-data body.
pub fn postMultipart(
    allocator: std.mem.Allocator,
    url: []const u8,
    bearer: ?[]const u8,
    boundary: []const u8,
    payload: []const u8,
) !Response {
    var headers = std.ArrayList(std.http.Header).init(allocator);
    defer headers.deinit();
    const content_type = try std.fmt.allocPrint(allocator, "multipart/form-data; boundary={s}", .{boundary});
    defer allocator.free(content_type);
    try headers.append(.{ .name = "Content-Type", .value = content_type });
    if (bearer) |token| {
        const value = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token});
        defer allocator.free(value);
        try headers.append(.{ .name = "Authorization", .value = value });
    }
    return rawPost(allocator, url, headers.items, payload);
}

fn rawPost(
    allocator: std.mem.Allocator,
    url: []const u8,
    headers: []const std.http.Header,
    payload: []const u8,
) !Response {
    var client: std.http.Client = .{ .allocator = allocator };
    defer client.deinit();

    var body = std.ArrayList(u8).init(allocator);
    errdefer body.deinit();

    const result = client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = payload,
        .extra_headers = headers,
        .response_storage = .{ .dynamic = &body },
        .max_append_size = 8 << 20,
    }) catch |e| {
        util.err("HTTP request to {s} failed: {s}", .{ url, @errorName(e) });
        return error.RequestFailed;
    };

    return .{
        .status = @intFromEnum(result.status),
        .body = try body.toOwnedSlice(),
    };
}

pub const GetOptions = struct {
    /// Verify the server certificate and host name. Set false for the
    /// self-signed certificate many PBX web interfaces ship with.
    verify_tls: bool = true,
    max_bytes: usize = 4 << 20,
};

/// GET a URL and collect the body. Supports http and https; HTTPS uses the
/// system trust store unless `verify_tls` is false.
pub fn get(allocator: std.mem.Allocator, url: []const u8, options: GetOptions) !Response {
    const uri = std.Uri.parse(url) catch {
        util.err("invalid URL '{s}'", .{url});
        return error.RequestFailed;
    };
    const host = if (uri.host) |h| componentText(h) else {
        util.err("URL '{s}' has no host", .{url});
        return error.RequestFailed;
    };
    const use_tls = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!use_tls and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        util.err("unsupported URL scheme '{s}' (use http or https)", .{uri.scheme});
        return error.RequestFailed;
    }
    const port: u16 = uri.port orelse if (use_tls) 443 else 80;

    var path = std.ArrayList(u8).init(allocator);
    defer path.deinit();
    if (uri.path.isEmpty()) {
        try path.append('/');
    } else {
        try path.appendSlice(componentText(uri.path));
    }
    if (uri.query) |q| {
        try path.append('?');
        try path.appendSlice(componentText(q));
    }

    var host_header = std.ArrayList(u8).init(allocator);
    defer host_header.deinit();
    const default_port: u16 = if (use_tls) 443 else 80;
    if (port == default_port) {
        try host_header.appendSlice(host);
    } else {
        try host_header.writer().print("{s}:{d}", .{ host, port });
    }

    const request = try std.fmt.allocPrint(
        allocator,
        "GET {s} HTTP/1.1\r\n" ++
            "Host: {s}\r\n" ++
            "User-Agent: voipdialer/0.1\r\n" ++
            "Accept: application/json, text/html;q=0.9, text/plain;q=0.8, */*;q=0.5\r\n" ++
            "Connection: close\r\n\r\n",
        .{ path.items, host_header.items },
    );
    defer allocator.free(request);

    const stream = std.net.tcpConnectToHost(allocator, host, port) catch |e| {
        util.err("cannot connect to {s}:{d}: {s}", .{ host, port, @errorName(e) });
        return error.RequestFailed;
    };
    defer stream.close();

    var conn = Conn{ .stream = stream };
    if (use_tls) {
        var bundle: std.crypto.Certificate.Bundle = .{};
        defer bundle.deinit(allocator);
        if (options.verify_tls) bundle.rescan(allocator) catch {};

        var tls = std.crypto.tls.Client.init(stream, .{
            .host = if (options.verify_tls) .{ .explicit = host } else .no_verification,
            .ca = if (options.verify_tls) .{ .bundle = bundle } else .no_verification,
        }) catch |e| {
            util.err("TLS handshake with {s} failed: {s}", .{ host, @errorName(e) });
            return error.RequestFailed;
        };
        // HTTP headers carry the length, so a truncation is detected above TLS.
        tls.allow_truncation_attacks = true;
        conn.tls = &tls;
    }

    conn.writeAll(request) catch |e| {
        util.err("could not send request to {s}: {s}", .{ host, @errorName(e) });
        return error.RequestFailed;
    };
    return readResponse(allocator, &conn, options.max_bytes);
}

fn componentText(component: std.Uri.Component) []const u8 {
    return switch (component) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
}

const Conn = struct {
    stream: std.net.Stream,
    tls: ?*std.crypto.tls.Client = null,

    fn read(self: *Conn, buffer: []u8) !usize {
        if (self.tls) |t| return t.read(self.stream, buffer);
        return self.stream.read(buffer);
    }

    fn writeAll(self: *Conn, bytes: []const u8) !void {
        if (self.tls) |t| return t.writeAll(self.stream, bytes);
        return self.stream.writeAll(bytes);
    }
};

fn readResponse(allocator: std.mem.Allocator, conn: *Conn, max_bytes: usize) !Response {
    var raw = std.ArrayList(u8).init(allocator);
    // The body is copied out below, so the whole response can go at every exit.
    defer raw.deinit();

    const limit = max_bytes + (64 << 10);
    var buf: [8192]u8 = undefined;
    while (raw.items.len < limit) {
        const n = conn.read(&buf) catch |e| {
            util.err("error reading the response: {s}", .{@errorName(e)});
            return error.RequestFailed;
        };
        if (n == 0) break;
        try raw.appendSlice(buf[0..n]);
    }
    if (raw.items.len >= limit) {
        util.err("response larger than {d} bytes", .{max_bytes});
        return error.RequestFailed;
    }

    const header_end = std.mem.indexOf(u8, raw.items, "\r\n\r\n") orelse {
        util.err("malformed HTTP response (no header terminator)", .{});
        return error.RequestFailed;
    };
    const head = raw.items[0..header_end];
    const body_raw = raw.items[header_end + 4 ..];

    const status = parseStatus(head) orelse {
        util.err("malformed HTTP status line", .{});
        return error.RequestFailed;
    };

    if (headerValue(head, "content-encoding")) |encoding| {
        if (indexOfIgnoreCase(encoding, "gzip") != null or indexOfIgnoreCase(encoding, "deflate") != null) {
            util.err("server sent a compressed ({s}) response, which is not supported", .{encoding});
            return error.RequestFailed;
        }
    }

    const chunked = if (headerValue(head, "transfer-encoding")) |te|
        indexOfIgnoreCase(te, "chunked") != null
    else
        false;

    const body = if (chunked)
        try dechunk(allocator, body_raw)
    else
        try allocator.dupe(u8, body_raw);

    return .{ .status = status, .body = body };
}

fn parseStatus(head: []const u8) ?u16 {
    var parts = std.mem.splitScalar(u8, head, ' ');
    const proto = parts.next() orelse return null;
    if (!std.mem.startsWith(u8, proto, "HTTP/")) return null;
    const code = parts.next() orelse return null;
    return std.fmt.parseInt(u16, code, 10) catch null;
}

fn headerValue(head: []const u8, wanted: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next(); // status line
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(name, wanted)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

fn dechunk(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();

    var i: usize = 0;
    while (i < data.len) {
        const line_end = std.mem.indexOfPos(u8, data, i, "\r\n") orelse break;
        const size_text = std.mem.trim(u8, data[i..line_end], " \t");
        const semi = std.mem.indexOfScalar(u8, size_text, ';') orelse size_text.len;
        const size = std.fmt.parseInt(usize, size_text[0..semi], 16) catch break;
        i = line_end + 2;
        if (size == 0) break;
        if (i + size > data.len) break;
        try out.appendSlice(data[i .. i + size]);
        i += size;
        if (i + 1 < data.len and data[i] == '\r' and data[i + 1] == '\n') i += 2;
    }
    return out.toOwnedSlice();
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// Build a multipart/form-data body. `parts` are name/value pairs; the final
/// `file` entry is optional.
pub const Part = struct { name: []const u8, value: []const u8 };

pub fn buildMultipart(
    allocator: std.mem.Allocator,
    boundary: []const u8,
    parts: []const Part,
    file_field: ?[]const u8,
    file_name: ?[]const u8,
    file_type: ?[]const u8,
    file_data: ?[]const u8,
) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const w = out.writer();

    for (parts) |part| {
        try w.print("--{s}\r\nContent-Disposition: form-data; name=\"{s}\"\r\n\r\n", .{ boundary, part.name });
        try w.writeAll(part.value);
        try w.writeAll("\r\n");
    }
    if (file_field) |field| {
        try w.print(
            "--{s}\r\nContent-Disposition: form-data; name=\"{s}\"; filename=\"{s}\"\r\nContent-Type: {s}\r\n\r\n",
            .{ boundary, field, file_name orelse "audio.wav", file_type orelse "audio/wav" },
        );
        try w.writeAll(file_data orelse "");
        try w.writeAll("\r\n");
    }
    try w.print("--{s}--\r\n", .{boundary});
    return out.toOwnedSlice();
}

test "chunked bodies are decoded" {
    const allocator = std.testing.allocator;
    const body = try dechunk(allocator, "4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n");
    defer allocator.free(body);
    try std.testing.expectEqualStrings("Wikipedia", body);
}

test "status line and headers" {
    const head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked";
    try std.testing.expectEqual(@as(u16, 200), parseStatus(head).?);
    try std.testing.expectEqualStrings("application/json", headerValue(head, "content-type").?);
    try std.testing.expectEqualStrings("chunked", headerValue(head, "transfer-encoding").?);
    try std.testing.expect(headerValue(head, "content-encoding") == null);
}

test "multipart body shape" {
    const allocator = std.testing.allocator;
    const body = try buildMultipart(
        allocator,
        "BOUND",
        &.{.{ .name = "model", .value = "whisper-1" }},
        "file",
        "call.wav",
        "audio/wav",
        "RIFFdata",
    );
    defer allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "name=\"model\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "filename=\"call.wav\"") != null);
    try std.testing.expect(std.mem.endsWith(u8, body, "--BOUND--\r\n"));
}
