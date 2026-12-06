//! SRTP and SRTCP (RFC 3711) with the default suite AES_CM_128_HMAC_SHA1_80,
//! plus the SDES key exchange attribute used in SDP (RFC 4568).
//!
//! MKI and re-keying are out of scope. Session keys are derived from a single
//! 16-byte master key and 14-byte master salt per direction.

const std = @import("std");
const rtp = @import("rtp.zig");

pub const suite_name = "AES_CM_128_HMAC_SHA1_80";
pub const tag_len = 10;
pub const master_key_len = 16;
pub const master_salt_len = 14;
pub const inline_len = master_key_len + master_salt_len;
/// Base64 length of `inline_len` bytes (no padding needed at 30 bytes).
pub const inline_base64_len = 40;

const AesCtx = @TypeOf(std.crypto.core.aes.Aes128.initEnc(undefined));

pub const Error = error{
    NotRtp,
    NotRtcp,
    BufferTooSmall,
    AuthFailed,
    Replay,
};

/// Is this SDP crypto suite one we can speak?
pub fn suiteSupported(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, suite_name);
}

/// Master key + salt as carried in `a=crypto:... inline:<base64>`.
pub const KeyMaterial = struct {
    key: [master_key_len]u8,
    salt: [master_salt_len]u8,

    pub fn generate() KeyMaterial {
        var km: KeyMaterial = undefined;
        std.crypto.random.bytes(&km.key);
        std.crypto.random.bytes(&km.salt);
        return km;
    }

    /// Parse the base64 part of an inline key, ignoring any `|mki|kdr`
    /// suffix.
    pub fn fromInline(text: []const u8) ?KeyMaterial {
        const key_part = if (std.mem.indexOfScalar(u8, text, '|')) |bar| text[0..bar] else text;
        const trimmed = std.mem.trim(u8, key_part, " \t\r\n");
        const size = std.base64.standard.Decoder.calcSizeForSlice(trimmed) catch return null;
        if (size != inline_len) return null;

        var raw: [inline_len]u8 = undefined;
        std.base64.standard.Decoder.decode(&raw, trimmed) catch return null;
        return .{
            .key = raw[0..master_key_len].*,
            .salt = raw[master_key_len..][0..master_salt_len].*,
        };
    }

    pub fn toInline(self: KeyMaterial) [inline_base64_len]u8 {
        var raw: [inline_len]u8 = undefined;
        @memcpy(raw[0..master_key_len], &self.key);
        @memcpy(raw[master_key_len..], &self.salt);

        var out: [inline_base64_len]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&out, &raw);
        return out;
    }
};

/// One direction of an SRTP stream.
pub const Context = struct {
    key: [16]u8,
    auth_key: [20]u8,
    salt: [14]u8,
    aes: AesCtx,

    // Sending state.
    tx_roc: u32 = 0,
    tx_last_seq: ?u16 = null,

    // Receiving state: highest index seen and a bitmask of it plus the 63
    // preceding indices (bit 0 is `peer_index` itself).
    peer_index: ?u64 = null,
    replay: u64 = 0,

    pub fn init(km: KeyMaterial) Context {
        var key: [16]u8 = undefined;
        var auth_key: [20]u8 = undefined;
        var salt: [14]u8 = undefined;
        prf(km.key, withLabel(km.salt, 0x00), &key);
        prf(km.key, withLabel(km.salt, 0x01), &auth_key);
        prf(km.key, withLabel(km.salt, 0x02), &salt);
        return fromSessionKeys(key, salt, auth_key);
    }

    fn fromSessionKeys(key: [16]u8, salt: [14]u8, auth_key: [20]u8) Context {
        return .{
            .key = key,
            .auth_key = auth_key,
            .salt = salt,
            .aes = std.crypto.core.aes.Aes128.initEnc(key),
        };
    }

    /// Encrypt the payload of one RTP packet in place and append the
    /// authentication tag. `buf` must have `tag_len` spare bytes after `len`.
    pub fn protect(self: *Context, buf: []u8, len: usize) Error!usize {
        const header_len = rtpHeaderLen(buf[0..len]) orelse return error.NotRtp;
        if (buf.len < len + tag_len) return error.BufferTooSmall;

        const seq = std.mem.readInt(u16, buf[2..4], .big);
        const ssrc = std.mem.readInt(u32, buf[8..12], .big);

        if (self.tx_last_seq) |last| {
            // Sender sequence numbers are monotonic; a drop means rollover.
            if (seq < last and last - seq > 0x8000) self.tx_roc +%= 1;
        }
        self.tx_last_seq = seq;
        const index = (@as(u64, self.tx_roc) << 16) | seq;

        cryptPayload(self.aes, self.salt, ssrc, index, buf[header_len..len]);

        var mac: [20]u8 = undefined;
        authTag(&self.auth_key, buf[0..len], self.tx_roc, &mac);
        @memcpy(buf[len..][0..tag_len], mac[0..tag_len]);
        return len + tag_len;
    }

    /// Verify, replay-check and decrypt one SRTP packet in place. Returns the
    /// length of the plain RTP packet.
    pub fn unprotect(self: *Context, buf: []u8, len: usize) Error!usize {
        if (len < rtp.header_len + tag_len) return error.NotRtp;
        const body_len = len - tag_len;
        const header_len = rtpHeaderLen(buf[0..body_len]) orelse return error.NotRtp;

        const seq = std.mem.readInt(u16, buf[2..4], .big);
        const ssrc = std.mem.readInt(u32, buf[8..12], .big);
        const index = self.guessIndex(seq);

        if (self.peer_index) |last| {
            if (index <= last) {
                const back = last - index;
                if (back >= 64) return error.Replay;
                if ((self.replay >> @intCast(back)) & 1 != 0) return error.Replay;
            }
        }

        var mac: [20]u8 = undefined;
        authTag(&self.auth_key, buf[0..body_len], @intCast(index >> 16), &mac);
        if (!std.crypto.timing_safe.eql([tag_len]u8, mac[0..tag_len].*, buf[body_len..][0..tag_len].*)) {
            return error.AuthFailed;
        }

        cryptPayload(self.aes, self.salt, ssrc, index, buf[header_len..body_len]);
        self.acceptIndex(index);
        return body_len;
    }

    fn acceptIndex(self: *Context, index: u64) void {
        if (self.peer_index) |last| {
            if (index > last) {
                const ahead = index - last;
                self.replay = if (ahead >= 64) 0 else self.replay << @intCast(ahead);
                self.peer_index = index;
            }
        } else {
            self.peer_index = index;
            self.replay = 0;
        }
        self.replay |= 1;
    }

    /// RFC 3711 3.3.1: recover the full 48-bit index from the 16-bit sequence
    /// number and the rollover counter.
    fn guessIndex(self: *Context, seq: u16) u64 {
        const last = self.peer_index orelse return seq;
        const roc: u32 = @intCast(last >> 16);
        const last_seq: u16 = @truncate(last);

        const delta = @as(i32, seq) - @as(i32, last_seq);
        if (delta > 0x8000 and roc > 0) {
            return (@as(u64, roc - 1) << 16) | seq;
        }
        if (delta < -0x8000) {
            return (@as(u64, roc + 1) << 16) | seq;
        }
        return (@as(u64, roc) << 16) | seq;
    }
};

/// The SRTCP index is 31 bits and the top bit of the word is the E flag.
pub const control_e_flag: u32 = 0x8000_0000;
pub const control_index_mask: u32 = 0x7FFF_FFFF;
/// Index word plus authentication tag, both appended to the RTCP packet.
pub const control_trailer_len = 4 + tag_len;
/// RFC 3711 3.4: the first eight octets (header, length and sender SSRC)
/// stay in the clear, the rest of the compound packet is encrypted.
const control_clear_len = 8;

/// One direction of an SRTCP stream (RFC 3711 3.4). RTCP is low-rate, so the
/// index is a plain 31-bit counter carried in each packet; SRTP and SRTCP use
/// separate session keys even though they share the master key.
pub const Control = struct {
    key: [16]u8,
    auth_key: [20]u8,
    salt: [14]u8,
    aes: AesCtx,

    /// Our next index; the peer's highest index and a replay bitmask.
    tx_index: u32 = 0,
    peer_index: ?u32 = null,
    replay: u64 = 0,

    pub fn init(km: KeyMaterial) Control {
        var key: [16]u8 = undefined;
        var auth_key: [20]u8 = undefined;
        var salt: [14]u8 = undefined;
        prf(km.key, withLabel(km.salt, 0x03), &key);
        prf(km.key, withLabel(km.salt, 0x04), &auth_key);
        prf(km.key, withLabel(km.salt, 0x05), &salt);
        return .{
            .key = key,
            .auth_key = auth_key,
            .salt = salt,
            .aes = std.crypto.core.aes.Aes128.initEnc(key),
        };
    }

    /// Encrypt an RTCP compound packet in place and append the E/index word
    /// and the authentication tag. `buf` needs `control_trailer_len` spare
    /// bytes after `len`.
    pub fn protect(self: *Control, buf: []u8, len: usize) Error!usize {
        if (len < control_clear_len) return error.NotRtcp;
        if (buf.len < len + control_trailer_len) return error.BufferTooSmall;

        const ssrc = std.mem.readInt(u32, buf[4..8], .big);
        const index = self.tx_index & control_index_mask;
        cryptPayload(self.aes, self.salt, ssrc, index, buf[control_clear_len..len]);

        std.mem.writeInt(u32, buf[len..][0..4], control_e_flag | index, .big);
        var mac: [20]u8 = undefined;
        controlTag(&self.auth_key, buf[0 .. len + 4], &mac);
        @memcpy(buf[len + 4 ..][0..tag_len], mac[0..tag_len]);

        self.tx_index = (index + 1) & control_index_mask;
        return len + control_trailer_len;
    }

    /// Verify, replay-check and decrypt one SRTCP packet in place. Returns the
    /// length of the plain RTCP packet.
    pub fn unprotect(self: *Control, buf: []u8, len: usize) Error!usize {
        if (len < control_clear_len + control_trailer_len) return error.NotRtcp;
        if ((buf[0] >> 6) != 2) return error.NotRtcp;
        const body_len = len - control_trailer_len;

        const index_word = std.mem.readInt(u32, buf[body_len..][0..4], .big);
        const index = index_word & control_index_mask;

        if (self.peer_index) |last| {
            if (index <= last) {
                const back = last - index;
                if (back >= 64) return error.Replay;
                if ((self.replay >> @intCast(back)) & 1 != 0) return error.Replay;
            }
        }

        var mac: [20]u8 = undefined;
        controlTag(&self.auth_key, buf[0 .. body_len + 4], &mac);
        if (!std.crypto.timing_safe.eql([tag_len]u8, mac[0..tag_len].*, buf[body_len + 4 ..][0..tag_len].*)) {
            return error.AuthFailed;
        }

        if ((index_word & control_e_flag) != 0) {
            const ssrc = std.mem.readInt(u32, buf[4..8], .big);
            cryptPayload(self.aes, self.salt, ssrc, index, buf[control_clear_len..body_len]);
        }

        if (self.peer_index) |last| {
            if (index > last) {
                const ahead = index - last;
                self.replay = if (ahead >= 64) 0 else self.replay << @intCast(ahead);
                self.peer_index = index;
            }
        } else {
            self.peer_index = index;
            self.replay = 0;
        }
        self.replay |= 1;
        return body_len;
    }
};

/// RFC 3711 4.2: the tag covers the packet plus the 32-bit rollover counter,
/// which is not carried on the wire.
fn authTag(auth_key: *const [20]u8, packet: []const u8, roc: u32, out: *[20]u8) void {
    var mac = std.crypto.auth.hmac.HmacSha1.init(auth_key);
    mac.update(packet);
    var counter: [4]u8 = undefined;
    std.mem.writeInt(u32, &counter, roc, .big);
    mac.update(&counter);
    mac.final(out);
}

/// SRTCP has no rollover counter: the packet, the E flag and the index are
/// authenticated as they appear on the wire (RFC 3711 4.2).
fn controlTag(auth_key: *const [20]u8, packet: []const u8, out: *[20]u8) void {
    var mac = std.crypto.auth.hmac.HmacSha1.init(auth_key);
    mac.update(packet);
    mac.final(out);
}

/// Length of the RTP header including CSRC list and extension header.
fn rtpHeaderLen(buf: []const u8) ?usize {
    if (buf.len < rtp.header_len) return null;
    if ((buf[0] >> 6) != 2) return null;

    var off: usize = rtp.header_len + @as(usize, buf[0] & 0x0F) * 4;
    if (buf.len < off) return null;

    if ((buf[0] & 0x10) != 0) {
        if (buf.len < off + 4) return null;
        const words = std.mem.readInt(u16, buf[off + 2 ..][0..2], .big);
        off += 4 + @as(usize, words) * 4;
        if (buf.len < off) return null;
    }
    return off;
}

/// RFC 3711 4.3.1: key_id is `label || r`, right-aligned against the master
/// salt. With the default key derivation rate of zero, `r` is all zeros.
fn withLabel(master_salt: [14]u8, label: u8) [14]u8 {
    var x = master_salt;
    x[7] ^= label;
    return x;
}

/// AES-CM PRF (RFC 3711 4.3.3): keystream over IV = x * 2^16.
fn prf(master_key: [16]u8, x: [14]u8, out: []u8) void {
    const aes = std.crypto.core.aes.Aes128.initEnc(master_key);
    var counter: [16]u8 = .{0} ** 16;
    counter[0..14].* = x;

    var off: usize = 0;
    while (off < out.len) {
        var block: [16]u8 = undefined;
        aes.encrypt(&block, &counter);
        const n = @min(16, out.len - off);
        @memcpy(out[off..][0..n], block[0..n]);
        off += n;
        increment(&counter);
    }
}

/// RFC 3711 4.1.1: IV = (k_s * 2^16) XOR (SSRC * 2^64) XOR (i * 2^16).
fn makeIv(salt: [14]u8, ssrc: u32, index: u64) [16]u8 {
    var iv: [16]u8 = .{0} ** 16;
    iv[0..14].* = salt;

    iv[4] ^= @truncate(ssrc >> 24);
    iv[5] ^= @truncate(ssrc >> 16);
    iv[6] ^= @truncate(ssrc >> 8);
    iv[7] ^= @truncate(ssrc);

    iv[8] ^= @truncate(index >> 40);
    iv[9] ^= @truncate(index >> 32);
    iv[10] ^= @truncate(index >> 24);
    iv[11] ^= @truncate(index >> 16);
    iv[12] ^= @truncate(index >> 8);
    iv[13] ^= @truncate(index);
    return iv;
}

fn cryptPayload(aes: AesCtx, salt: [14]u8, ssrc: u32, index: u64, data: []u8) void {
    var counter = makeIv(salt, ssrc, index);
    var off: usize = 0;
    while (off < data.len) {
        var keystream: [16]u8 = undefined;
        aes.encrypt(&keystream, &counter);
        const n = @min(16, data.len - off);
        for (data[off..][0..n], 0..) |*byte, i| byte.* ^= keystream[i];
        off += n;
        increment(&counter);
    }
}

fn increment(counter: *[16]u8) void {
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        counter[i] +%= 1;
        if (counter[i] != 0) return;
    }
}

// --- tests ------------------------------------------------------------------

const rfc_master_key = [16]u8{ 0xE1, 0xF9, 0x7A, 0x0D, 0x3E, 0x01, 0x8B, 0xE0, 0xD6, 0x4F, 0xA3, 0x2C, 0x06, 0xDE, 0x41, 0x39 };
const rfc_master_salt = [14]u8{ 0x0E, 0xC6, 0x75, 0xAD, 0x49, 0x8A, 0xFE, 0xEB, 0xB6, 0x96, 0x0B, 0x3A, 0xAB, 0xE6 };

test "rfc 3711 appendix B.3 key derivation vectors" {
    var ctx = Context.init(.{ .key = rfc_master_key, .salt = rfc_master_salt });

    // cipher key: C61E7A93744F39EE10734AFE3FF7A087
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xC6, 0x1E, 0x7A, 0x93, 0x74, 0x4F, 0x39, 0xEE, 0x10, 0x73, 0x4A, 0xFE, 0x3F, 0xF7, 0xA0, 0x87 }, &ctx.key);
    // cipher salt: 30CBBC08863D8C85D49DB34A9AE1
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x30, 0xCB, 0xBC, 0x08, 0x86, 0x3D, 0x8C, 0x85, 0xD4, 0x9D, 0xB3, 0x4A, 0x9A, 0xE1 }, &ctx.salt);
    // auth key (first 20 octets): CEBE321F6FF7716B6FD4AB49AF256A156D38BAA4
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xCE, 0xBE, 0x32, 0x1F, 0x6F, 0xF7, 0x71, 0x6B, 0x6F, 0xD4, 0xAB, 0x49, 0xAF, 0x25, 0x6A, 0x15, 0x6D, 0x38, 0xBA, 0xA4 }, &ctx.auth_key);
}

test "rfc 3711 appendix B.2 AES-CM keystream" {
    // Session salt F0F1...FC FD, SSRC 0, index 0: the first keystream block
    // must be E03EAD0935C95E80E166B16DD92B4EB4.
    const salt = [14]u8{ 0xF0, 0xF1, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8, 0xF9, 0xFA, 0xFB, 0xFC, 0xFD };
    const key = [16]u8{ 0x2B, 0x7E, 0x15, 0x16, 0x28, 0xAE, 0xD2, 0xA6, 0xAB, 0xF7, 0x15, 0x88, 0x09, 0xCF, 0x4F, 0x3C };
    var ctx = Context.fromSessionKeys(key, salt, [_]u8{0} ** 20);

    var packet: [rtp.header_len + 16 + tag_len]u8 = [_]u8{0} ** (rtp.header_len + 16 + tag_len);
    packet[0] = 0x80; // RTP v2
    packet[1] = 0x00; // PCMU
    // seq, timestamp and SSRC stay zero, as in the test vector.
    const n = try ctx.protect(&packet, rtp.header_len + 16);
    try std.testing.expectEqual(@as(usize, rtp.header_len + 16 + tag_len), n);

    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 0xE0, 0x3E, 0xAD, 0x09, 0x35, 0xC9, 0x5E, 0x80, 0xE1, 0x66, 0xB1, 0x6D, 0xD9, 0x2B, 0x4E, 0xB4 },
        packet[rtp.header_len..][0..16],
    );
}

test "protect and unprotect round trip" {
    const km = KeyMaterial{ .key = rfc_master_key, .salt = rfc_master_salt };
    var tx = Context.init(km);
    var rx = Context.init(km);

    var packet: [rtp.header_len + 160 + tag_len]u8 = undefined;
    const payload = "the quick brown fox jumps over the lazy dog, repeatedly";
    @memcpy(packet[rtp.header_len..][0..payload.len], payload);

    const h = rtp.Header{ .marker = true, .payload_type = 0, .sequence = 4242, .timestamp = 160, .ssrc = 0xDEADBEEF };
    const plain_len = rtp.write(&packet, h, payload).?;
    const sealed = try tx.protect(&packet, plain_len);
    try std.testing.expectEqual(plain_len + tag_len, sealed);
    try std.testing.expect(!std.mem.eql(u8, packet[rtp.header_len..][0..payload.len], payload));

    const opened = try rx.unprotect(&packet, sealed);
    try std.testing.expectEqual(plain_len, opened);
    try std.testing.expectEqualStrings(payload, packet[rtp.header_len..][0..payload.len]);

    const view = rtp.parse(packet[0..opened]).?;
    try std.testing.expectEqual(@as(u16, 4242), view.header.sequence);
    try std.testing.expectEqualStrings(payload, view.payload);
}

test "tampered packets are rejected" {
    const km = KeyMaterial{ .key = rfc_master_key, .salt = rfc_master_salt };
    var tx = Context.init(km);
    var rx = Context.init(km);

    var packet: [rtp.header_len + 32 + tag_len]u8 = [_]u8{0} ** (rtp.header_len + 32 + tag_len);
    const plain_len = rtp.write(&packet, .{ .sequence = 1, .ssrc = 7 }, "0123456789abcdef").?;
    const sealed = try tx.protect(&packet, plain_len);
    packet[rtp.header_len] ^= 0xFF;

    try std.testing.expectError(error.AuthFailed, rx.unprotect(&packet, sealed));
}

test "replayed packets are rejected" {
    const km = KeyMaterial{ .key = rfc_master_key, .salt = rfc_master_salt };
    var tx = Context.init(km);
    var rx = Context.init(km);

    var packet: [rtp.header_len + 16 + tag_len]u8 = [_]u8{0} ** (rtp.header_len + 16 + tag_len);
    const plain_len = rtp.write(&packet, .{ .sequence = 10, .ssrc = 99 }, "payload payload!").?;
    const sealed = try tx.protect(&packet, plain_len);

    _ = try rx.unprotect(&packet, sealed);
    try std.testing.expectError(error.Replay, rx.unprotect(&packet, sealed));

    // A different packet with an older sequence number is still accepted
    // inside the replay window.
    var older: [rtp.header_len + 4 + tag_len]u8 = [_]u8{0} ** (rtp.header_len + 4 + tag_len);
    const older_len = rtp.write(&older, .{ .sequence = 9, .ssrc = 99 }, "abcd").?;
    const older_sealed = try tx.protect(&older, older_len);
    _ = try rx.unprotect(&older, older_sealed);
}

test "sequence rollover advances the index" {
    const km = KeyMaterial{ .key = rfc_master_key, .salt = rfc_master_salt };
    var tx = Context.init(km);
    var rx = Context.init(km);

    var before: [rtp.header_len + 4 + tag_len]u8 = [_]u8{0} ** (rtp.header_len + 4 + tag_len);
    var after: [rtp.header_len + 4 + tag_len]u8 = [_]u8{0} ** (rtp.header_len + 4 + tag_len);

    const a = rtp.write(&before, .{ .sequence = 65535, .ssrc = 5 }, "wxyz").?;
    const sealed_a = try tx.protect(&before, a);
    _ = try rx.unprotect(&before, sealed_a);

    const b = rtp.write(&after, .{ .sequence = 0, .ssrc = 5 }, "wxyz").?;
    const sealed_b = try tx.protect(&after, b);
    try std.testing.expectEqual(@as(u32, 1), tx.tx_roc);
    try std.testing.expectEqual(@as(u64, 65536), rx.guessIndex(0));
    _ = try rx.unprotect(&after, sealed_b);
    try std.testing.expectEqual(@as(?u64, 65536), rx.peer_index);
}

test "inline key encoding round trip" {
    const km = KeyMaterial{ .key = rfc_master_key, .salt = rfc_master_salt };
    const text = km.toInline();
    try std.testing.expectEqual(@as(usize, inline_base64_len), text.len);

    const parsed = KeyMaterial.fromInline(&text).?;
    try std.testing.expectEqualSlices(u8, &km.key, &parsed.key);
    try std.testing.expectEqualSlices(u8, &km.salt, &parsed.salt);

    // An MKI suffix is ignored.
    const with_mki = try std.fmt.allocPrint(std.testing.allocator, "{s}|0102030405", .{text});
    defer std.testing.allocator.free(with_mki);
    try std.testing.expectEqualSlices(u8, &km.salt, &KeyMaterial.fromInline(with_mki).?.salt);

    try std.testing.expectEqual(@as(?KeyMaterial, null), KeyMaterial.fromInline("too-short"));
    try std.testing.expectEqual(@as(?KeyMaterial, null), KeyMaterial.fromInline("!!!!"));
}

test "suite names match case-insensitively" {
    try std.testing.expect(suiteSupported("AES_CM_128_HMAC_SHA1_80"));
    try std.testing.expect(suiteSupported("aes_cm_128_hmac_sha1_80"));
    try std.testing.expect(!suiteSupported("AES_CM_128_HMAC_SHA1_32"));
}

test "ffmpeg srtcp vector" {
    // FFmpeg's libavformat/tests/srtp.c, AES_CM_128_HMAC_SHA1_80: one RR
    // about 0x87654321 carried with SRTCP index 3. The plaintext is what
    // that vector decrypts to, so re-encrypting it must give it back.
    const km = KeyMaterial.fromInline("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmn").?;
    const plain_packet = [_]u8{
        0x81, 0xC9, 0x00, 0x07, 0x12, 0x34, 0x56, 0x78,
        0x87, 0x65, 0x43, 0x21, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x12, 0x34, 0x00, 0x00, 0x06, 0x9E,
        0xC7, 0x30, 0x69, 0xBA, 0x00, 0x00, 0x01, 0xFD,
    };
    const sealed_packet = [_]u8{
        0x81, 0xC9, 0x00, 0x07, 0x12, 0x34, 0x56, 0x78,
        0x8A, 0xAC, 0xDC, 0xA5, 0x4C, 0xF6, 0x78, 0xA6,
        0x62, 0x8F, 0x24, 0xDA, 0x6C, 0x09, 0x3F, 0xA9,
        0x28, 0x7A, 0xB5, 0x7F, 0x1F, 0x0F, 0xC9, 0x35,
        0x80, 0x00, 0x00, 0x03, 0xE9, 0x3B, 0xC0, 0x5C,
        0x0C, 0x06, 0x9F, 0xAB, 0xC0, 0xDE,
    };

    var rx = Control.init(km);
    var buf: [64]u8 = [_]u8{0} ** 64;
    @memcpy(buf[0..sealed_packet.len], &sealed_packet);
    const plain = try rx.unprotect(&buf, sealed_packet.len);
    try std.testing.expectEqualSlices(u8, &plain_packet, buf[0..plain]);
    try std.testing.expectEqual(@as(?u32, 3), rx.peer_index);

    var tx = Control.init(km);
    tx.tx_index = 3;
    @memcpy(buf[0..plain_packet.len], &plain_packet);
    const n = try tx.protect(&buf, plain_packet.len);
    try std.testing.expectEqual(sealed_packet.len, n);
    try std.testing.expectEqualSlices(u8, &sealed_packet, buf[0..n]);
}

test "srtcp keeps the header in the clear and counts the index" {
    const km = KeyMaterial{ .key = rfc_master_key, .salt = rfc_master_salt };
    var tx = Control.init(km);
    var rx = Control.init(km);

    const plain_packet = [_]u8{ 0x81, 0xC9, 0x00, 0x07, 0xDE, 0xAD, 0xBE, 0xEF } ++ [_]u8{0x11} ** 24;
    var buf: [plain_packet.len + control_trailer_len]u8 = undefined;
    @memcpy(buf[0..plain_packet.len], &plain_packet);

    const n = try tx.protect(&buf, plain_packet.len);
    try std.testing.expectEqual(@as(u32, 1), tx.tx_index);
    // The first eight octets stay readable, so the receiver knows who reports.
    try std.testing.expectEqualSlices(u8, plain_packet[0..8], buf[0..8]);
    try std.testing.expect(!std.mem.eql(u8, plain_packet[8..], buf[8..plain_packet.len]));
    const index = std.mem.readInt(u32, buf[plain_packet.len..][0..4], .big);
    try std.testing.expectEqual(control_e_flag, index);

    const plain = try rx.unprotect(&buf, n);
    try std.testing.expectEqual(plain_packet.len, plain);
    try std.testing.expectEqualSlices(u8, &plain_packet, buf[0..plain]);
    try std.testing.expectError(error.Replay, rx.unprotect(&buf, n));

    // The tag covers the header too, so a flipped byte is rejected before
    // anything is decrypted.
    var again: [plain_packet.len + control_trailer_len]u8 = undefined;
    @memcpy(again[0..plain_packet.len], &plain_packet);
    const m = try tx.protect(&again, plain_packet.len);
    again[9] ^= 0xFF;
    try std.testing.expectError(error.AuthFailed, rx.unprotect(&again, m));

    // An RTCP packet too short to carry a report is not SRTCP either.
    var short = [_]u8{ 0x80, 0xC9, 0x00, 0x00 };
    try std.testing.expectError(error.NotRtcp, tx.protect(&short, short.len));
}

test "srtcp session keys differ from the srtp ones" {
    const km = KeyMaterial{ .key = rfc_master_key, .salt = rfc_master_salt };
    const media = Context.init(km);
    const control = Control.init(km);

    // RFC 3711 4.3.2 derives SRTCP keys under labels 0x03 to 0x05, so the
    // same master key never encrypts two streams the same way.
    try std.testing.expect(!std.mem.eql(u8, &media.key, &control.key));
    try std.testing.expect(!std.mem.eql(u8, &media.auth_key, &control.auth_key));
    try std.testing.expect(!std.mem.eql(u8, &media.salt, &control.salt));
}
