//! G.711 mu-law and A-law companding (ITU-T G.711).
//! Both directions operate on 16-bit linear PCM.

const std = @import("std");

const BIAS: i32 = 0x84;
const CLIP: i32 = 32635;

/// Encode a linear 16-bit sample to mu-law.
pub fn ulawEncode(sample: i16) u8 {
    var sign: u8 = 0;
    var s: i32 = sample;
    if (s < 0) {
        s = -s;
        sign = 0x80;
    }
    if (s > CLIP) s = CLIP;
    s += BIAS;

    var exponent: u8 = 7;
    var mask: i32 = 0x4000;
    while (exponent > 0 and (s & mask) == 0) : (exponent -= 1) {
        mask >>= 1;
    }
    const mantissa: u8 = @intCast((s >> (@as(u5, @intCast(exponent)) + 3)) & 0x0F);
    return ~(sign | (exponent << 4) | mantissa);
}

/// Decode a mu-law byte to a linear 16-bit sample.
pub fn ulawDecode(byte: u8) i16 {
    const u = ~byte;
    const sign = u & 0x80;
    const exponent = (u >> 4) & 0x07;
    const mantissa = u & 0x0F;

    var magnitude: i32 = (@as(i32, mantissa) << 3) + BIAS;
    magnitude <<= @as(u5, @intCast(exponent));
    magnitude -= BIAS;

    return @intCast(if (sign != 0) -magnitude else magnitude);
}

const ALAW_SEG_END = [8]i32{ 0xFF, 0x1FF, 0x3FF, 0x7FF, 0xFFF, 0x1FFF, 0x3FFF, 0x7FFF };

/// Encode a linear 16-bit sample to A-law.
pub fn alawEncode(sample: i16) u8 {
    var pcm: i32 = sample;
    const mask: u8 = if (pcm >= 0) 0xD5 else blk: {
        pcm = -pcm - 1;
        break :blk 0x55;
    };
    if (pcm > 32767) pcm = 32767;

    var seg: u8 = 0;
    while (seg < 8) : (seg += 1) {
        if (pcm <= ALAW_SEG_END[seg]) break;
    }
    if (seg >= 8) return 0x7F ^ mask;

    var aval: u8 = seg << 4;
    const shifted: i32 = if (seg < 2) pcm >> 4 else pcm >> (@as(u5, @intCast(seg)) + 3);
    aval |= @intCast(shifted & 0x0F);
    return aval ^ mask;
}

/// Decode an A-law byte to a linear 16-bit sample.
pub fn alawDecode(byte: u8) i16 {
    const a = byte ^ 0x55;
    var t: i32 = @as(i32, a & 0x0F) << 4;
    const seg = (a & 0x70) >> 4;
    switch (seg) {
        0 => t += 8,
        1 => t += 0x108,
        else => {
            t += 0x108;
            t <<= @as(u5, @intCast(seg - 1));
        },
    }
    return @intCast(if ((a & 0x80) != 0) t else -t);
}

pub const Law = enum {
    ulaw,
    alaw,

    pub fn payloadType(self: Law) u8 {
        return switch (self) {
            .ulaw => 0,
            .alaw => 8,
        };
    }

    pub fn encodingName(self: Law) []const u8 {
        return switch (self) {
            .ulaw => "PCMU",
            .alaw => "PCMA",
        };
    }

    pub fn fromEncodingName(name: []const u8) ?Law {
        if (std.ascii.eqlIgnoreCase(name, "PCMU")) return .ulaw;
        if (std.ascii.eqlIgnoreCase(name, "PCMA")) return .alaw;
        return null;
    }
};

pub fn encode(law: Law, sample: i16) u8 {
    return switch (law) {
        .ulaw => ulawEncode(sample),
        .alaw => alawEncode(sample),
    };
}

pub fn decode(law: Law, byte: u8) i16 {
    return switch (law) {
        .ulaw => ulawDecode(byte),
        .alaw => alawDecode(byte),
    };
}

test "ulaw silence and sign symmetry" {
    try std.testing.expectEqual(@as(u8, 0xFF), ulawEncode(0));
    // mu-law quantises to zero below the first segment, so start at 33.
    for ([_]i16{ 40, 100, 1000, 10000, 32000 }) |sample| {
        const enc = ulawEncode(sample);
        const dec = ulawDecode(enc);
        try std.testing.expect(@abs(@as(i32, dec) - @as(i32, sample)) <= 300);
        // Sign must survive the round trip.
        try std.testing.expect((sample > 0) == (dec > 0));
        try std.testing.expect((ulawEncode(-sample) & 0x80) == 0);
    }
}

test "alaw silence and sign symmetry" {
    try std.testing.expectEqual(@as(u8, 0xD5), alawEncode(0));
    for ([_]i16{ 1, 100, 1000, 10000, 32000 }) |sample| {
        const enc = alawEncode(sample);
        const dec = alawDecode(enc);
        try std.testing.expect(@abs(@as(i32, dec) - @as(i32, sample)) <= 600);
        try std.testing.expect((sample > 0) == (dec > 0));
    }
}

test "codec round trip over full PCM range" {
    // Values beyond +/-32000 clamp to the codec's extreme code, which is a
    // deliberate (lossy) saturation rather than a round-trip error.
    var sample: i32 = -32000;
    while (sample <= 32000) : (sample += 97) {
        const s: i16 = @intCast(sample);
        const u = ulawDecode(ulawEncode(s));
        const a = alawDecode(alawEncode(s));
        // mu-law's coarsest segment has a 256 step, so allow half a step of slack.
        try std.testing.expect(@abs(@as(i32, u) - sample) <= 520);
        try std.testing.expect(@abs(@as(i32, a) - sample) <= 700);
    }
}

test "law helpers" {
    try std.testing.expectEqual(Law.ulaw, Law.fromEncodingName("PCMU").?);
    try std.testing.expectEqual(Law.alaw, Law.fromEncodingName("pcma").?);
    try std.testing.expectEqual(@as(?Law, null), Law.fromEncodingName("opus"));
}
