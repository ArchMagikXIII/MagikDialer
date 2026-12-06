//! Minimal RTP (RFC 3550) packet parsing and serialization.

const std = @import("std");

pub const header_len = 12;

pub const Header = struct {
    marker: bool = false,
    payload_type: u7 = 0,
    sequence: u16 = 0,
    timestamp: u32 = 0,
    ssrc: u32 = 0,
};

pub const View = struct {
    header: Header,
    payload: []const u8,
    /// Offset of the payload inside the parsed buffer.
    payload_offset: usize,
};

pub fn parse(buf: []const u8) ?View {
    if (buf.len < header_len) return null;
    const first = buf[0];
    if ((first >> 6) != 2) return null;

    const padding = (first & 0x20) != 0;
    const extension = (first & 0x10) != 0;
    const csrc_count: usize = first & 0x0F;

    var off: usize = header_len + csrc_count * 4;
    if (buf.len < off) return null;

    if (extension) {
        if (buf.len < off + 4) return null;
        const words = std.mem.readInt(u16, buf[off + 2 ..][0..2], .big);
        off += 4 + @as(usize, words) * 4;
        if (buf.len < off) return null;
    }

    var end = buf.len;
    if (padding) {
        const pad = buf[buf.len - 1];
        if (pad == 0 or pad > end - off) return null;
        end -= pad;
    }

    return .{
        .header = .{
            .marker = (buf[1] & 0x80) != 0,
            .payload_type = @intCast(buf[1] & 0x7F),
            .sequence = std.mem.readInt(u16, buf[2..4], .big),
            .timestamp = std.mem.readInt(u32, buf[4..8], .big),
            .ssrc = std.mem.readInt(u32, buf[8..12], .big),
        },
        .payload = buf[off..end],
        .payload_offset = off,
    };
}

/// Write a header + payload into `buf`; returns the total packet length.
pub fn write(buf: []u8, h: Header, payload: []const u8) ?usize {
    const total = header_len + payload.len;
    if (buf.len < total) return null;

    buf[0] = 0x80; // version 2, no padding, no extension, no CSRC
    buf[1] = (if (h.marker) @as(u8, 0x80) else 0) | @as(u8, h.payload_type);
    std.mem.writeInt(u16, buf[2..4], h.sequence, .big);
    std.mem.writeInt(u32, buf[4..8], h.timestamp, .big);
    std.mem.writeInt(u32, buf[8..12], h.ssrc, .big);
    @memcpy(buf[header_len..total], payload);
    return total;
}

test "rtp round trip" {
    var buf: [64]u8 = undefined;
    const payload = "hello rtp";
    const n = write(&buf, .{ .marker = true, .payload_type = 0, .sequence = 42, .timestamp = 160, .ssrc = 0xDEADBEEF }, payload).?;
    try std.testing.expectEqual(@as(usize, header_len + payload.len), n);

    const v = parse(buf[0..n]).?;
    try std.testing.expect(v.header.marker);
    try std.testing.expectEqual(@as(u7, 0), v.header.payload_type);
    try std.testing.expectEqual(@as(u16, 42), v.header.sequence);
    try std.testing.expectEqual(@as(u32, 160), v.header.timestamp);
    try std.testing.expectEqualStrings(payload, v.payload);
}

test "rtp rejects non-rtp and short packets" {
    try std.testing.expectEqual(@as(?View, null), parse("INVITE sip:x SIP/2.0\r\n"));
    try std.testing.expectEqual(@as(?View, null), parse(&[_]u8{ 0x80, 0x00 }));
}

test "rtp honours padding" {
    var buf: [32]u8 = undefined;
    buf[0] = 0xA0; // version 2 + padding bit
    buf[1] = 0x00;
    std.mem.writeInt(u16, buf[2..4], 1, .big);
    std.mem.writeInt(u32, buf[4..8], 0, .big);
    std.mem.writeInt(u32, buf[8..12], 0, .big);
    buf[12] = 'a';
    buf[13] = 'b';
    buf[14] = 0;
    buf[15] = 2; // 2 padding bytes, including the count itself
    const v = parse(buf[0..16]).?;
    try std.testing.expectEqualStrings("ab", v.payload);
}
