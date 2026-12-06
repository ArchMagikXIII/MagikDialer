//! Audio codec abstraction: G.711, G.722 and Opus behind one interface.
//!
//! Every codec here works on 20 ms frames. G.711/G.722 run at 8 kHz, Opus at
//! 16 kHz (wideband); `rtpClock` is what RTP timestamps advance by, which for
//! G.722 (8000) and Opus (48000) differs from the PCM sample rate.

const std = @import("std");
const g711 = @import("g711.zig");
const g722 = @import("g722.zig");
const opus = @import("opus.zig");

pub const Error = error{
    Unsupported,
    CodecUnavailable,
    EncodeFailed,
    DecodeFailed,
    BufferTooSmall,
};

pub const Kind = enum {
    pcmu,
    pcma,
    g722,
    opus,

    /// SDP encoding name.
    pub fn name(self: Kind) []const u8 {
        return switch (self) {
            .pcmu => "PCMU",
            .pcma => "PCMA",
            .g722 => "G722",
            .opus => "opus",
        };
    }

    /// Human readable name for status output.
    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .pcmu => "G.711 mu-law",
            .pcma => "G.711 A-law",
            .g722 => "G.722",
            .opus => "Opus",
        };
    }

    pub fn payloadType(self: Kind) u8 {
        return switch (self) {
            .pcmu => 0,
            .pcma => 8,
            .g722 => 9,
            .opus => 111,
        };
    }

    /// RTP timestamp clock rate.
    pub fn rtpClock(self: Kind) u32 {
        return switch (self) {
            .pcmu, .pcma, .g722 => 8000,
            .opus => 48000,
        };
    }

    /// PCM rate the media pipeline runs at.
    pub fn sampleRate(self: Kind) u32 {
        return switch (self) {
            .pcmu, .pcma, .g722 => 8000,
            .opus => 16000,
        };
    }

    pub fn samplesPerFrame(self: Kind) usize {
        return self.sampleRate() / 50;
    }

    pub fn fmtp(self: Kind) ?[]const u8 {
        return switch (self) {
            .opus => "minptime=20;useinbandfec=1",
            else => null,
        };
    }

    pub fn fromName(encoding: []const u8) ?Kind {
        if (std.ascii.eqlIgnoreCase(encoding, "pcmu") or std.ascii.eqlIgnoreCase(encoding, "ulaw")) return .pcmu;
        if (std.ascii.eqlIgnoreCase(encoding, "pcma") or std.ascii.eqlIgnoreCase(encoding, "alaw")) return .pcma;
        if (std.ascii.eqlIgnoreCase(encoding, "g722")) return .g722;
        if (std.ascii.eqlIgnoreCase(encoding, "opus")) return .opus;
        return null;
    }

    /// Is the codec usable on this machine right now?
    pub fn available(self: Kind) bool {
        return switch (self) {
            .pcmu, .pcma => true,
            .g722 => blk: {
                var lib = g722.Lib.load() catch break :blk false;
                lib.close();
                break :blk true;
            },
            .opus => blk: {
                var lib = opus.Lib.load() catch break :blk false;
                lib.close();
                break :blk true;
            },
        };
    }
};

/// A live encoder/decoder pair for one codec.
pub const Codec = struct {
    kind: Kind,
    payload_type: u8,
    g722_lib: ?*g722.Lib = null,
    opus_lib: ?*opus.Lib = null,
    g722_enc: ?g722.Encoder = null,
    g722_dec: ?g722.Decoder = null,
    opus_enc: ?opus.Encoder = null,
    opus_dec: ?opus.Decoder = null,

    pub fn init(kind: Kind, payload_type: u8) Error!Codec {
        var self = Codec{ .kind = kind, .payload_type = payload_type };
        errdefer self.deinit();

        switch (kind) {
            .pcmu, .pcma => {},
            .g722 => {
                const allocator = std.heap.page_allocator;
                const lib = allocator.create(g722.Lib) catch return Error.CodecUnavailable;
                errdefer allocator.destroy(lib);
                lib.* = g722.Lib.load() catch return Error.CodecUnavailable;
                self.g722_lib = lib;
                self.g722_enc = g722.Encoder.init(lib) catch return Error.CodecUnavailable;
                self.g722_dec = g722.Decoder.init(lib) catch return Error.CodecUnavailable;
            },
            .opus => {
                const allocator = std.heap.page_allocator;
                const lib = allocator.create(opus.Lib) catch return Error.CodecUnavailable;
                errdefer allocator.destroy(lib);
                lib.* = opus.Lib.load() catch return Error.CodecUnavailable;
                self.opus_lib = lib;
                self.opus_enc = opus.Encoder.init(lib) catch return Error.CodecUnavailable;
                self.opus_dec = opus.Decoder.init(lib) catch return Error.CodecUnavailable;
            },
        }
        return self;
    }

    pub fn deinit(self: *Codec) void {
        if (self.g722_enc) |*e| e.deinit();
        if (self.g722_dec) |*d| d.deinit();
        if (self.opus_enc) |*e| e.deinit();
        if (self.opus_dec) |*d| d.deinit();
        self.g722_enc = null;
        self.g722_dec = null;
        self.opus_enc = null;
        self.opus_dec = null;

        if (self.g722_lib) |lib| {
            lib.close();
            std.heap.page_allocator.destroy(lib);
            self.g722_lib = null;
        }
        if (self.opus_lib) |lib| {
            lib.close();
            std.heap.page_allocator.destroy(lib);
            self.opus_lib = null;
        }
    }

    pub fn samplesPerFrame(self: Codec) usize {
        return self.kind.samplesPerFrame();
    }

    pub fn pcmBytesPerFrame(self: Codec) usize {
        return self.samplesPerFrame() * 2;
    }

    /// Encode one 20 ms frame of 16-bit PCM. `out` should hold at least 1500 bytes.
    pub fn encode(self: *Codec, pcm: []const i16, out: []u8) Error![]const u8 {
        const samples = self.samplesPerFrame();
        if (pcm.len < samples) return Error.EncodeFailed;

        switch (self.kind) {
            .pcmu, .pcma => {
                if (out.len < samples) return Error.BufferTooSmall;
                const law: g711.Law = if (self.kind == .pcmu) .ulaw else .alaw;
                for (pcm[0..samples], 0..) |sample, i| out[i] = g711.encode(law, sample);
                return out[0..samples];
            },
            .g722 => {
                const enc = &(self.g722_enc orelse return Error.CodecUnavailable);
                return enc.encode(pcm, out) catch Error.EncodeFailed;
            },
            .opus => {
                const enc = &(self.opus_enc orelse return Error.CodecUnavailable);
                return enc.encode(pcm, out) catch Error.EncodeFailed;
            },
        }
    }

    /// Decode one RTP payload into 16-bit PCM. Returns the decoded samples.
    pub fn decode(self: *Codec, payload: []const u8, out: []i16) Error![]const i16 {
        if (payload.len == 0) return Error.DecodeFailed;

        switch (self.kind) {
            .pcmu, .pcma => {
                if (out.len < payload.len) return Error.BufferTooSmall;
                const law: g711.Law = if (self.kind == .pcmu) .ulaw else .alaw;
                for (payload, 0..) |byte, i| out[i] = g711.decode(law, byte);
                return out[0..payload.len];
            },
            .g722 => {
                const dec = &(self.g722_dec orelse return Error.CodecUnavailable);
                return dec.decode(payload, out) catch Error.DecodeFailed;
            },
            .opus => {
                const dec = &(self.opus_dec orelse return Error.CodecUnavailable);
                return dec.decode(payload, out) catch Error.DecodeFailed;
            },
        }
    }
};

test "g711 codec frame round trip" {
    var c = try Codec.init(.pcmu, 0);
    defer c.deinit();

    var pcm: [160]i16 = undefined;
    for (&pcm, 0..) |*s, i| s.* = @intCast(@as(i32, @intCast(i)) * 100 - 8000);

    var payload: [1500]u8 = undefined;
    const encoded = try c.encode(&pcm, &payload);
    try std.testing.expectEqual(@as(usize, 160), encoded.len);

    var decoded: [160]i16 = undefined;
    const out = try c.decode(encoded, &decoded);
    try std.testing.expectEqual(@as(usize, 160), out.len);
    for (pcm, out) |a, b| {
        try std.testing.expect(@abs(@as(i32, a) - @as(i32, b)) <= 300);
    }
}

test "opus frame round trip" {
    var c = Codec.init(.opus, 111) catch return error.SkipZigTest;
    defer c.deinit();

    try std.testing.expectEqual(@as(usize, 320), c.samplesPerFrame());
    var pcm: [320]i16 = undefined;
    for (&pcm, 0..) |*s, i| {
        const t = @as(f64, @floatFromInt(i)) / 16000.0;
        s.* = @intFromFloat(12000.0 * @sin(2.0 * std.math.pi * 440.0 * t));
    }

    var payload: [1500]u8 = undefined;
    const encoded = try c.encode(&pcm, &payload);
    try std.testing.expect(encoded.len > 0);
    try std.testing.expect(encoded.len < 1500);

    var decoded: [320]i16 = undefined;
    const out = try c.decode(encoded, &decoded);
    try std.testing.expect(out.len > 0);
}

test "g722 frame round trip" {
    var c = Codec.init(.g722, 9) catch return error.SkipZigTest;
    defer c.deinit();

    try std.testing.expectEqual(@as(usize, 160), c.samplesPerFrame());
    var pcm: [160]i16 = undefined;
    for (&pcm, 0..) |*s, i| {
        const t = @as(f64, @floatFromInt(i)) / 8000.0;
        s.* = @intFromFloat(12000.0 * @sin(2.0 * std.math.pi * 440.0 * t));
    }

    var payload: [1500]u8 = undefined;
    const encoded = try c.encode(&pcm, &payload);
    try std.testing.expect(encoded.len > 0);
    try std.testing.expect(encoded.len <= 160);

    var decoded: [320]i16 = undefined;
    const out = try c.decode(encoded, &decoded);
    try std.testing.expect(out.len > 0);
    try std.testing.expectEqual(@as(usize, 160), out.len);

    // The waveform must survive: compare energy of input and output.
    var in_energy: f64 = 0;
    var out_energy: f64 = 0;
    for (pcm, 0..) |s, i| {
        in_energy += @as(f64, @floatFromInt(s)) * @as(f64, @floatFromInt(s));
        out_energy += @as(f64, @floatFromInt(out[i])) * @as(f64, @floatFromInt(out[i]));
    }
    try std.testing.expect(out_energy > in_energy * 0.25);
}

test "codec kind metadata" {
    try std.testing.expectEqual(@as(u8, 9), Kind.g722.payloadType());
    try std.testing.expectEqual(@as(u32, 8000), Kind.g722.rtpClock());
    try std.testing.expectEqual(@as(u32, 48000), Kind.opus.rtpClock());
    try std.testing.expectEqual(@as(u32, 16000), Kind.opus.sampleRate());
    try std.testing.expectEqual(Kind.pcma, Kind.fromName("PCMA").?);
    try std.testing.expectEqual(Kind.opus, Kind.fromName("OPUS").?);
    try std.testing.expect(Kind.pcmu.available());
}
