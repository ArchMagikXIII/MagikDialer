//! SDP (RFC 4566) offer/answer handling for audio + optional video.
//!
//! Audio streams keep every offered payload type, so negotiation can pick the
//! best codec both sides support instead of whatever appeared first.

const std = @import("std");
const g711 = @import("g711.zig");
const codec = @import("codec.zig");
const srtp = @import("srtp.zig");

pub const Kind = enum { audio, video };

/// Transport protocol of an m= line.
pub const Proto = enum { rtp, savp };

/// `a=crypto:<tag> <suite> inline:<base64>` (RFC 4568, SDES).
pub const Crypto = struct {
    tag: u8,
    suite: []const u8,
    inline_key: []const u8,

    pub fn supported(self: Crypto) bool {
        return srtp.suiteSupported(self.suite);
    }
};

/// Non-audio payload types that need special handling.
pub const Codec = union(enum) {
    telephone_event: u8, // payload type, DTMF
    h264: u8, // payload type
    unknown: struct { payload_type: u8, encoding: []const u8 },
};

pub const max_payloads = 8;

pub const Payload = struct {
    payload_type: u8 = 0,
    encoding: []const u8 = "",
    clock_rate: u32 = 8000,
    fmtp: ?[]const u8 = null,

    pub fn kind(self: Payload) ?codec.Kind {
        return codec.Kind.fromName(self.encoding);
    }
};

pub const Stream = struct {
    kind: Kind,
    port: u16,
    proto: Proto = .rtp,
    crypto: ?Crypto = null,
    codec: Codec = .{ .unknown = .{ .payload_type = 0, .encoding = "" } },
    payloads: [max_payloads]Payload = [_]Payload{.{}} ** max_payloads,
    payload_count: u8 = 0,
    direction: Direction = .sendrecv,

    pub fn addPayload(self: *Stream, p: Payload) void {
        // Update in place if the type is already known (rtpmap after m=).
        var i: usize = 0;
        while (i < self.payload_count) : (i += 1) {
            if (self.payloads[i].payload_type == p.payload_type) {
                self.payloads[i] = p;
                return;
            }
        }
        if (self.payload_count < max_payloads) {
            self.payloads[self.payload_count] = p;
            self.payload_count += 1;
        }
    }

    pub fn findPayload(self: *const Stream, payload_type: u8) ?Payload {
        for (self.payloads[0..self.payload_count]) |p| {
            if (p.payload_type == payload_type) return p;
        }
        return null;
    }

    pub fn findKind(self: *const Stream, k: codec.Kind) ?Payload {
        for (self.payloads[0..self.payload_count]) |p| {
            if (p.kind()) |pk| {
                if (pk == k) return p;
            }
        }
        return null;
    }

    pub fn hasKind(self: *const Stream, k: codec.Kind) bool {
        return self.findKind(k) != null;
    }

    pub fn payloadType(self: Stream) u8 {
        return switch (self.codec) {
            .telephone_event => |pt| pt,
            .h264 => |pt| pt,
            .unknown => |u| u.payload_type,
        };
    }
};

pub const Direction = enum { sendrecv, sendonly, recvonly, inactive };

pub const Session = struct {
    /// IP from the session or media level `c=` line, if present.
    connection_ip: ?[]const u8 = null,
    audio: ?Stream = null,
    video: ?Stream = null,
    /// All streams in the order they appeared, for diagnostics.
    all: []Stream = &.{},
};

pub const OfferOptions = struct {
    session_id: u64,
    local_ip: []const u8,
    audio_port: u16,
    /// Codecs to offer, in preference order. Falls back to PCMU when empty.
    audio_codecs: []const codec.Kind = &.{.pcmu},
    telephone_event_pt: ?u8 = 101,
    video_port: ?u16 = null,
    video_pt: u8 = 96,
    video_profile_level_id: []const u8 = "42E01E",
    /// Media direction advertised for every stream (hold uses sendonly).
    direction: Direction = .sendrecv,
    /// Base64 master key + salt for SDES SRTP; enables RTP/SAVP when set.
    srtp_key: ?[]const u8 = null,
};

fn appendDirection(list: *std.ArrayList(u8), dir: Direction) !void {
    try list.appendSlice("a=");
    try list.appendSlice(switch (dir) {
        .sendrecv => "sendrecv",
        .sendonly => "sendonly",
        .recvonly => "recvonly",
        .inactive => "inactive",
    });
    try list.appendSlice("\r\n");
}

/// Write `a=rtpmap` (and any `a=fmtp`) for one audio codec.
fn appendCodec(list: *std.ArrayList(u8), k: codec.Kind, pt: u8, clock: u32) !void {
    const w = list.writer();
    try w.print("a=rtpmap:{d} {s}/{d}", .{ pt, k.name(), clock });
    if (k == .opus) try w.writeAll("/2");
    try w.writeAll("\r\n");
    if (k.fmtp()) |fmtp| try w.print("a=fmtp:{d} {s}\r\n", .{ pt, fmtp });
}

/// Build an SDP offer. Caller owns the returned buffer.
pub fn buildOffer(allocator: std.mem.Allocator, opts: OfferOptions) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const w = out.writer();

    try w.print(
        "v=0\r\no=- {d} {d} IN IP4 {s}\r\ns=voipdialer\r\nc=IN IP4 {s}\r\nt=0 0\r\na=tool:voipdialer\r\n",
        .{ opts.session_id, opts.session_id, opts.local_ip, opts.local_ip },
    );

    // Deduplicate while preserving preference order.
    var list: [8]codec.Kind = undefined;
    var len: usize = 0;
    for (opts.audio_codecs) |k| {
        var seen = false;
        for (list[0..len]) |x| {
            if (x == k) seen = true;
        }
        if (!seen and len < list.len) {
            list[len] = k;
            len += 1;
        }
    }
    if (len == 0) {
        list[0] = .pcmu;
        len = 1;
    }

    try w.print("m=audio {d} {s}", .{ opts.audio_port, if (opts.srtp_key != null) "RTP/SAVP" else "RTP/AVP" });
    for (list[0..len]) |k| try w.print(" {d}", .{k.payloadType()});
    if (opts.telephone_event_pt) |pt| try w.print(" {d}", .{pt});
    try w.writeAll("\r\n");

    for (list[0..len]) |k| {
        try appendCodec(&out, k, k.payloadType(), if (k == .opus) 48000 else 8000);
    }
    if (opts.telephone_event_pt) |pt| {
        try w.print("a=rtpmap:{d} telephone-event/8000\r\n", .{pt});
        try w.print("a=fmtp:{d} 0-16\r\n", .{pt});
    }
    if (opts.srtp_key) |key| {
        try w.print("a=crypto:1 {s} inline:{s}\r\n", .{ srtp.suite_name, key });
    }
    try appendDirection(&out, opts.direction);

    if (opts.video_port) |vport| {
        try w.print("m=video {d} RTP/AVP {d}\r\n", .{ vport, opts.video_pt });
        try w.print("a=rtpmap:{d} H264/90000\r\n", .{opts.video_pt});
        try w.print("a=fmtp:{d} packetization-mode=1;profile-level-id={s}\r\n", .{ opts.video_pt, opts.video_profile_level_id });
        try appendDirection(&out, opts.direction);
    }

    return out.toOwnedSlice();
}

pub const AnswerRequest = struct {
    local_ip: []const u8,
    audio_port: u16,
    telephone_event_pt: ?u8 = 101,
    /// Codecs we are willing to use, in preference order. Empty accepts the
    /// first supported codec the caller offered.
    audio_codecs: []const codec.Kind = &.{},
    video_port: ?u16 = null,
    /// Accept the offered H.264 payload type when present.
    video_profile_level_id: []const u8 = "42E01E",
    /// Our base64 key material; SRTP is answered when the offer is RTP/SAVP
    /// with a suite we support.
    srtp_key: ?[]const u8 = null,
};

pub const Answer = struct {
    sdp: []u8,
    audio_kind: codec.Kind,
    audio_payload_type: u8,
    telephone_event_pt: ?u8,
    video_pt: ?u8,
    /// True when the answer uses RTP/SAVP.
    srtp: bool = false,
    /// The offer's inline key (points into the offer's SDP body).
    remote_crypto_inline: ?[]const u8 = null,
};

/// Pick the codec to answer with. Returns the offered payload we will use.
fn chooseAudio(stream: Stream, preferred: []const codec.Kind) ?Payload {
    if (preferred.len == 0) {
        for (stream.payloads[0..stream.payload_count]) |p| {
            if (p.kind() != null and codec.Kind.fromName(p.encoding) != null) return p;
        }
        return null;
    }
    for (preferred) |want| {
        if (stream.findKind(want)) |p| return p;
    }
    return null;
}

fn findTelephoneEvent(offer: Session) ?Payload {
    for (offer.all) |s| {
        if (s.kind != .audio) continue;
        for (s.payloads[0..s.payload_count]) |p| {
            if (std.ascii.eqlIgnoreCase(p.encoding, "telephone-event")) return p;
        }
    }
    return null;
}

/// Build an answer to `offer`. Returns null when no common audio codec exists.
pub fn buildAnswer(allocator: std.mem.Allocator, offer: Session, req: AnswerRequest) !?Answer {
    const remote_audio = offer.audio orelse return null;
    const chosen = chooseAudio(remote_audio, req.audio_codecs) orelse return null;
    const chosen_kind = chosen.kind() orelse return null;

    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const w = out.writer();

    try w.print(
        "v=0\r\no=- {d} {d} IN IP4 {s}\r\ns=voipdialer\r\nc=IN IP4 {s}\r\nt=0 0\r\na=tool:voipdialer\r\n",
        .{ std.time.milliTimestamp(), std.time.milliTimestamp(), req.local_ip, req.local_ip },
    );

    const te = findTelephoneEvent(offer);
    const te_pt: ?u8 = if (te) |t| t.payload_type else null;

    const remote_crypto = remote_audio.crypto;
    const use_srtp = req.srtp_key != null and remote_audio.proto == .savp and
        remote_crypto != null and remote_crypto.?.supported();

    try w.print("m=audio {d} {s} {d}", .{ req.audio_port, if (use_srtp) "RTP/SAVP" else "RTP/AVP", chosen.payload_type });
    if (te_pt) |pt| try w.print(" {d}", .{pt});
    try w.writeAll("\r\n");
    try appendCodec(&out, chosen_kind, chosen.payload_type, chosen.clock_rate);
    if (te) |t| {
        try w.print("a=rtpmap:{d} telephone-event/8000\r\n", .{t.payload_type});
        try w.print("a=fmtp:{d} 0-16\r\n", .{t.payload_type});
    }
    if (use_srtp) {
        try w.print("a=crypto:1 {s} inline:{s}\r\n", .{ srtp.suite_name, req.srtp_key.? });
    }
    try appendDirection(&out, .sendrecv);

    var video_pt: ?u8 = null;
    if (req.video_port) |vport| {
        if (offer.video) |rv| {
            if (rv.codec == .h264) {
                video_pt = rv.payloadType();
                try w.print("m=video {d} RTP/AVP {d}\r\n", .{ vport, video_pt.? });
                try w.print("a=rtpmap:{d} H264/90000\r\n", .{video_pt.?});
                try w.print("a=fmtp:{d} packetization-mode=1;profile-level-id={s}\r\n", .{ video_pt.?, req.video_profile_level_id });
                try appendDirection(&out, .sendrecv);
            }
        }
    }

    return .{
        .sdp = try out.toOwnedSlice(),
        .audio_kind = chosen_kind,
        .audio_payload_type = chosen.payload_type,
        .telephone_event_pt = te_pt,
        .video_pt = video_pt,
        .srtp = use_srtp,
        .remote_crypto_inline = if (use_srtp) remote_crypto.?.inline_key else null,
    };
}

fn parseDirection(value: []const u8) ?Direction {
    const v = std.mem.trim(u8, value, " \r\n");
    if (std.mem.eql(u8, v, "sendrecv")) return .sendrecv;
    if (std.mem.eql(u8, v, "sendonly")) return .sendonly;
    if (std.mem.eql(u8, v, "recvonly")) return .recvonly;
    if (std.mem.eql(u8, v, "inactive")) return .inactive;
    return null;
}

/// Payload type to codec for the static RTP/AVP assignments (RFC 3551).
fn staticEncoding(pt: u8) ?[]const u8 {
    return switch (pt) {
        0 => "PCMU",
        8 => "PCMA",
        9 => "G722",
        else => null,
    };
}

/// Parse an SDP body. Slices in the result point into `body`.
pub fn parse(allocator: std.mem.Allocator, body: []const u8) !Session {
    var streams = std.ArrayList(Stream).init(allocator);
    errdefer streams.deinit();

    var connection_ip: ?[]const u8 = null;
    var current: ?Stream = null;

    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimRight(u8, raw, "\r");
        if (line.len < 2 or line[1] != '=') continue;
        const key = line[0];
        const value = line[2..];

        switch (key) {
            'c' => {
                // c=IN IP4 1.2.3.4
                var it = std.mem.tokenizeScalar(u8, value, ' ');
                _ = it.next(); // IN
                _ = it.next(); // IP4/IP6
                if (it.next()) |addr| {
                    if (connection_ip == null) connection_ip = addr;
                }
            },
            'm' => {
                if (current) |c| try streams.append(c);
                current = null;
                var it = std.mem.tokenizeScalar(u8, value, ' ');
                const kind_str = it.next() orelse continue;
                const kind: Kind = if (std.mem.eql(u8, kind_str, "audio"))
                    .audio
                else if (std.mem.eql(u8, kind_str, "video"))
                    .video
                else
                    continue;
                const port_str = it.next() orelse continue;
                var port_it = std.mem.splitScalar(u8, port_str, '/');
                const port = std.fmt.parseInt(u16, port_it.first(), 10) catch 0;
                const proto = it.next() orelse continue;
                if (!std.mem.eql(u8, proto, "RTP/AVP") and !std.mem.eql(u8, proto, "RTP/SAVP")) continue;

                var stream = Stream{
                    .kind = kind,
                    .port = port,
                    .proto = if (std.mem.eql(u8, proto, "RTP/SAVP")) .savp else .rtp,
                };
                // The m= line lists payload types; static ones are known
                // without an rtpmap, dynamic ones get filled in by rtpmap.
                while (it.next()) |pt_str| {
                    const pt = std.fmt.parseInt(u8, pt_str, 10) catch continue;
                    if (staticEncoding(pt)) |enc| {
                        stream.addPayload(.{ .payload_type = pt, .encoding = enc });
                    } else {
                        stream.addPayload(.{ .payload_type = pt, .encoding = "" });
                    }
                }
                current = stream;
            },
            'a' => {
                if (current == null) continue;
                if (std.mem.startsWith(u8, value, "rtpmap:")) {
                    var it = std.mem.tokenizeScalar(u8, value["rtpmap:".len..], ' ');
                    const pt_str = it.next() orelse continue;
                    const enc_str = it.next() orelse continue;
                    const pt = std.fmt.parseInt(u8, pt_str, 10) catch continue;
                    var enc_it = std.mem.tokenizeScalar(u8, enc_str, '/');
                    const enc = enc_it.next() orelse continue;
                    const rate = if (enc_it.next()) |r| std.fmt.parseInt(u32, r, 10) catch 8000 else 8000;

                    current.?.addPayload(.{ .payload_type = pt, .encoding = enc, .clock_rate = rate });

                    if (std.ascii.eqlIgnoreCase(enc, "telephone-event")) {
                        current.?.codec = .{ .telephone_event = pt };
                    } else if (std.ascii.eqlIgnoreCase(enc, "H264")) {
                        current.?.codec = .{ .h264 = pt };
                    } else if (codec.Kind.fromName(enc) == null and current.?.codec == .unknown) {
                        current.?.codec = .{ .unknown = .{ .payload_type = pt, .encoding = enc } };
                    }
                } else if (std.mem.startsWith(u8, value, "fmtp:")) {
                    const rest = value["fmtp:".len..];
                    if (std.mem.indexOfScalar(u8, rest, ' ')) |space| {
                        const pt = std.fmt.parseInt(u8, rest[0..space], 10) catch continue;
                        current.?.addPayload(.{
                            .payload_type = pt,
                            .encoding = if (current.?.findPayload(pt)) |p| p.encoding else "",
                            .clock_rate = if (current.?.findPayload(pt)) |p| p.clock_rate else 8000,
                            .fmtp = std.mem.trimRight(u8, rest[space + 1 ..], "\r\n"),
                        });
                    }
                } else if (std.mem.startsWith(u8, value, "crypto:")) {
                    const rest = value["crypto:".len..];
                    var it = std.mem.tokenizeScalar(u8, rest, ' ');
                    const tag = std.fmt.parseInt(u8, it.next() orelse continue, 10) catch continue;
                    const suite = it.next() orelse continue;
                    var inline_key: ?[]const u8 = null;
                    while (it.next()) |token| {
                        if (std.mem.startsWith(u8, token, "inline:")) {
                            inline_key = std.mem.trimRight(u8, token["inline:".len..], " \r\n");
                        }
                    }
                    current.?.crypto = .{
                        .tag = tag,
                        .suite = suite,
                        .inline_key = inline_key orelse continue,
                    };
                } else if (parseDirection(value)) |d| {
                    current.?.direction = d;
                }
            },
            else => {},
        }
    }
    if (current) |c| try streams.append(c);

    var session = Session{ .connection_ip = connection_ip };
    for (streams.items) |s| {
        switch (s.kind) {
            // Prefer an audio stream that carries a codec we can actually decode.
            .audio => {
                const supported = blk: {
                    for (s.payloads[0..s.payload_count]) |p| {
                        if (p.kind()) |_| break :blk true;
                    }
                    break :blk false;
                };
                if (session.audio == null or
                    (supported and !anySupported(session.audio.?)))
                {
                    session.audio = s;
                }
            },
            .video => if (session.video == null) {
                session.video = s;
            },
        }
    }
    session.all = try streams.toOwnedSlice();
    return session;
}

fn anySupported(s: Stream) bool {
    for (s.payloads[0..s.payload_count]) |p| {
        if (p.kind()) |_| return true;
    }
    return false;
}

pub fn deinitSession(allocator: std.mem.Allocator, session: *const Session) void {
    allocator.free(session.all);
}

test "parse a typical offer" {
    const body =
        \\v=0
        \\o=- 123 2 IN IP4 10.0.0.5
        \\s=-
        \\c=IN IP4 10.0.0.5
        \\t=0 0
        \\m=audio 4000 RTP/AVP 0 101
        \\a=rtpmap:0 PCMU/8000
        \\a=rtpmap:101 telephone-event/8000
        \\a=fmtp:101 0-16
        \\a=sendrecv
        \\m=video 4002 RTP/AVP 96
        \\a=rtpmap:96 H264/90000
        \\a=fmtp:96 packetization-mode=1
        \\
    ;
    const allocator = std.testing.allocator;
    const s = try parse(allocator, body);
    defer deinitSession(allocator, &s);

    try std.testing.expectEqualStrings("10.0.0.5", s.connection_ip.?);
    try std.testing.expectEqual(@as(u16, 4000), s.audio.?.port);
    try std.testing.expectEqual(codec.Kind.pcmu, s.audio.?.findKind(.pcmu).?.kind().?);
    try std.testing.expectEqual(@as(u16, 4002), s.video.?.port);
    try std.testing.expectEqual(@as(u8, 96), s.video.?.codec.h264);
}

test "parse multi-codec audio and pick the best common codec" {
    const body =
        \\v=0
        \\c=IN IP4 10.0.0.5
        \\m=audio 4000 RTP/AVP 111 0 8 101
        \\a=rtpmap:111 opus/48000/2
        \\a=fmtp:111 minptime=20
        \\a=rtpmap:0 PCMU/8000
        \\a=rtpmap:8 PCMA/8000
        \\a=rtpmap:101 telephone-event/8000
        \\
    ;
    const allocator = std.testing.allocator;
    const s = try parse(allocator, body);
    defer deinitSession(allocator, &s);

    try std.testing.expect(s.audio.?.hasKind(.opus));
    try std.testing.expect(s.audio.?.hasKind(.pcmu));
    try std.testing.expect(s.audio.?.hasKind(.pcma));

    // Preference order decides: PCMU beats Opus here.
    const answer = (try buildAnswer(allocator, s, .{
        .local_ip = "5.6.7.8",
        .audio_port = 7000,
        .audio_codecs = &.{ .pcmu, .opus },
    })).?;
    defer allocator.free(answer.sdp);
    try std.testing.expectEqual(codec.Kind.pcmu, answer.audio_kind);
    try std.testing.expectEqual(@as(u8, 0), answer.audio_payload_type);
    try std.testing.expectEqual(@as(?u8, 101), answer.telephone_event_pt);
    try std.testing.expect(std.mem.indexOf(u8, answer.sdp, "m=audio 7000 RTP/AVP 0 101") != null);

    // Or Opus when we prefer it.
    const answer2 = (try buildAnswer(allocator, s, .{
        .local_ip = "5.6.7.8",
        .audio_port = 7000,
        .audio_codecs = &.{ .opus, .pcmu },
    })).?;
    defer allocator.free(answer2.sdp);
    try std.testing.expectEqual(codec.Kind.opus, answer2.audio_kind);
    try std.testing.expectEqual(@as(u8, 111), answer2.audio_payload_type);
    try std.testing.expect(std.mem.indexOf(u8, answer2.sdp, "a=rtpmap:111 opus/48000/2") != null);
    try std.testing.expect(std.mem.indexOf(u8, answer2.sdp, "m=audio 7000 RTP/AVP 111 101") != null);
}

test "build offer then parse it back" {
    const allocator = std.testing.allocator;
    const offer = try buildOffer(allocator, .{
        .session_id = 99,
        .local_ip = "192.168.1.10",
        .audio_port = 5004,
        .audio_codecs = &.{ .g722, .pcmu },
        .video_port = 5006,
    });
    defer allocator.free(offer);

    const s = try parse(allocator, offer);
    defer deinitSession(allocator, &s);
    try std.testing.expectEqual(@as(u16, 5004), s.audio.?.port);
    try std.testing.expect(s.audio.?.hasKind(.g722));
    try std.testing.expect(s.audio.?.hasKind(.pcmu));
    try std.testing.expectEqual(@as(u8, 96), s.video.?.codec.h264);
}

test "hold offers sendonly and resume offers sendrecv" {
    const allocator = std.testing.allocator;

    const held = try buildOffer(allocator, .{
        .session_id = 7,
        .local_ip = "10.0.0.2",
        .audio_port = 4002,
        .video_port = 4004,
        .direction = .sendonly,
    });
    defer allocator.free(held);
    try std.testing.expect(std.mem.indexOf(u8, held, "a=sendonly") != null);
    try std.testing.expect(std.mem.indexOf(u8, held, "a=sendrecv") == null);

    const parsed = try parse(allocator, held);
    defer deinitSession(allocator, &parsed);
    try std.testing.expectEqual(Direction.sendonly, parsed.audio.?.direction);

    const resumed = try buildOffer(allocator, .{
        .session_id = 8,
        .local_ip = "10.0.0.2",
        .audio_port = 4002,
        .direction = .sendrecv,
    });
    defer allocator.free(resumed);
    try std.testing.expect(std.mem.indexOf(u8, resumed, "a=sendrecv") != null);
    try std.testing.expect(std.mem.indexOf(u8, resumed, "a=sendonly") == null);
}

test "answer matches the offered codec" {
    const allocator = std.testing.allocator;
    const body =
        \\v=0
        \\c=IN IP4 1.2.3.4
        \\m=audio 9000 RTP/AVP 8
        \\a=rtpmap:8 PCMA/8000
        \\
    ;
    const s = try parse(allocator, body);
    defer deinitSession(allocator, &s);

    const no_match = try buildAnswer(allocator, s, .{ .local_ip = "5.6.7.8", .audio_port = 7000, .audio_codecs = &.{.opus} });
    try std.testing.expectEqual(@as(?Answer, null), no_match);

    const answer = (try buildAnswer(allocator, s, .{ .local_ip = "5.6.7.8", .audio_port = 7000, .audio_codecs = &.{ .pcmu, .pcma } })).?;
    defer allocator.free(answer.sdp);
    try std.testing.expectEqual(codec.Kind.pcma, answer.audio_kind);
    try std.testing.expect(std.mem.indexOf(u8, answer.sdp, "m=audio 7000 RTP/AVP 8") != null);
    try std.testing.expectEqual(@as(?u8, null), answer.video_pt);
}

test "offer uses CRLF line endings" {
    const allocator = std.testing.allocator;
    const offer = try buildOffer(allocator, .{ .session_id = 1, .local_ip = "1.2.3.4", .audio_port = 4000 });
    defer allocator.free(offer);
    var i: usize = 0;
    while (i < offer.len) : (i += 1) {
        if (offer[i] == '\n') try std.testing.expect(i > 0 and offer[i - 1] == '\r');
    }
}

test "srtp offer encodes a crypto attribute and parses back" {
    const allocator = std.testing.allocator;
    const key = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    const offer = try buildOffer(allocator, .{
        .session_id = 7,
        .local_ip = "1.2.3.4",
        .audio_port = 4000,
        .audio_codecs = &.{.pcmu},
        .srtp_key = key,
    });
    defer allocator.free(offer);

    try std.testing.expect(std.mem.indexOf(u8, offer, "m=audio 4000 RTP/SAVP 0 101") != null);
    try std.testing.expect(std.mem.indexOf(u8, offer, "a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:" ++ "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA") != null);

    const parsed = try parse(allocator, offer);
    defer deinitSession(allocator, &parsed);
    try std.testing.expectEqual(Proto.savp, parsed.audio.?.proto);
    try std.testing.expectEqualStrings(key, parsed.audio.?.crypto.?.inline_key);
    try std.testing.expect(parsed.audio.?.crypto.?.supported());

    // Answer with our own key: still RTP/SAVP, and the peer's key is exposed.
    const answer = (try buildAnswer(allocator, parsed, .{
        .local_ip = "5.6.7.8",
        .audio_port = 7000,
        .srtp_key = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
    })).?;
    defer allocator.free(answer.sdp);
    try std.testing.expect(answer.srtp);
    try std.testing.expectEqualStrings(key, answer.remote_crypto_inline.?);
    try std.testing.expect(std.mem.indexOf(u8, answer.sdp, "m=audio 7000 RTP/SAVP 0 101") != null);
    try std.testing.expect(std.mem.indexOf(u8, answer.sdp, "inline:BBBB") != null);
}

test "srtp is not answered without an offered key" {
    const allocator = std.testing.allocator;
    const plain = try buildOffer(allocator, .{ .session_id = 1, .local_ip = "1.2.3.4", .audio_port = 4000 });
    defer allocator.free(plain);
    const parsed = try parse(allocator, plain);
    defer deinitSession(allocator, &parsed);
    try std.testing.expectEqual(Proto.rtp, parsed.audio.?.proto);

    const answer = (try buildAnswer(allocator, parsed, .{
        .local_ip = "5.6.7.8",
        .audio_port = 7000,
        .srtp_key = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
    })).?;
    defer allocator.free(answer.sdp);
    try std.testing.expect(!answer.srtp);
    try std.testing.expectEqual(@as(?[]const u8, null), answer.remote_crypto_inline);
    try std.testing.expect(std.mem.indexOf(u8, answer.sdp, "RTP/AVP") != null);
}

test "answer includes video only when offered" {
    const allocator = std.testing.allocator;
    const s = try parse(allocator,
        \\v=0
        \\c=IN IP4 1.2.3.4
        \\m=audio 9000 RTP/AVP 0
        \\a=rtpmap:0 PCMU/8000
        \\m=video 9002 RTP/AVP 96
        \\a=rtpmap:96 H264/90000
        \\
    );
    defer deinitSession(allocator, &s);

    const answer = (try buildAnswer(allocator, s, .{ .local_ip = "5.6.7.8", .audio_port = 7000, .video_port = 7002 })).?;
    defer allocator.free(answer.sdp);
    try std.testing.expectEqual(@as(?u8, 96), answer.video_pt);
    try std.testing.expect(std.mem.indexOf(u8, answer.sdp, "m=video 7002 RTP/AVP 96") != null);
}
