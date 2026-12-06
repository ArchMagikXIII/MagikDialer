//! Minimal RTCP (RFC 3550): sender and receiver reports, plus the loss,
//! jitter and round trip accounting behind them.
//!
//! A two-party call only needs SR, RR, SDES (CNAME) and the report block;
//! feedback profiles (AVPF, NACK, REMB) are out of scope, and `srtp.zig`
//! adds the SRTCP envelope around these packets. The
//! sequence and jitter maths follow RFC 3550 A.1 and A.8, so the numbers in a
//! report mean the same thing to any other implementation.

const std = @import("std");

/// Average interval between compound packets (RFC 3550 6.2: one report every
/// 5 s for a single user with the default bandwidth).
pub const interval_ms: u64 = 5000;
/// The first report goes out early, so the peer sees media arriving (and gets
/// a loss figure) before the first five-second interval is up.
pub const first_report_ms: u64 = 1000;
/// RTCP goes to the RTP port + 1 unless the peer says otherwise.
pub const port_offset: u16 = 1;
pub const max_packet = 1500;

pub const pt_sender_report: u8 = 200;
pub const pt_receiver_report: u8 = 201;
pub const pt_sdes: u8 = 202;

/// 1900-01-01 (the NTP epoch) to 1970-01-01, in seconds.
const ntp_unix_offset_s: i64 = 2208988800;

pub const ReportBlock = struct {
    ssrc: u32,
    fraction_lost: u8 = 0,
    cumulative_lost: i32 = 0,
    extended_max_seq: u32 = 0,
    jitter: u32 = 0,
    // Middle 32 bits of the peer's last SR and our delay in answering it.
    lsr: u32 = 0,
    dlsr: u32 = 0,
};

pub const SenderInfo = struct {
    ssrc: u32,
    ntp: u64,
    rtp_ts: u32,
    packets: u32,
    octets: u32,
};

/// The 64-bit NTP timestamp (RFC 3550 4) for a wall clock in milliseconds.
pub fn ntpStamp(now_ms: i64) u64 {
    const ms: i64 = @max(now_ms, 0);
    const secs: u64 = @intCast(@divTrunc(ms, 1000) + ntp_unix_offset_s);
    const frac: u64 = @intCast(@divTrunc(@mod(ms, 1000) * (@as(i64, 1) << 32), 1000));
    return (secs << 32) | (frac & 0xFFFF_FFFF);
}

/// The middle 32 bits of the NTP timestamp: the units LSR, DLSR and the round
/// trip time are expressed in.
pub fn ntpMid(now_ms: i64) u32 {
    const ms: i64 = @max(now_ms, 0);
    const secs: i64 = @divTrunc(ms, 1000) + ntp_unix_offset_s;
    const frac: i64 = @divTrunc(@mod(ms, 1000) * 65536, 1000);
    return (@as(u32, @intCast(secs & 0xFFFF)) << 16) | @as(u32, @intCast(frac & 0xFFFF));
}

/// Delay since the last SR, in units of 1/65536 s (the DLSR field).
pub fn delayUnits(ms: u64) u32 {
    return @intCast(@min(ms * 65536 / 1000, std.math.maxInt(u32)));
}

/// Round trip time in microseconds from a report block that echoes one of our
/// SRs (RFC 3550 6.4.1): the arrival time, minus the time we sent the SR,
/// minus the peer's delay before it answered.
pub fn roundTrip(lsr: u32, dlsr: u32, now_ms: i64) u32 {
    const units = ntpMid(now_ms) -% lsr -% dlsr;
    return @intCast(@min(@as(u64, units) * std.time.us_per_s / 65536, std.math.maxInt(u32)));
}

fn writeHeader(buf: []u8, count: u8, pt: u8) void {
    buf[0] = 0x80 | (count & 0x1F); // version 2, no padding, `count` blocks
    buf[1] = pt;
}

fn writeLength(buf: []u8, total: usize) void {
    std.mem.writeInt(u16, buf[2..4], @intCast(total / 4 - 1), .big);
}

fn putBlock(buf: []u8, at: usize, b: ReportBlock) void {
    std.mem.writeInt(u32, buf[at..][0..4], b.ssrc, .big);
    const lost: u32 = @bitCast(b.cumulative_lost);
    const word = (@as(u32, b.fraction_lost) << 24) | (lost & 0x00FF_FFFF);
    std.mem.writeInt(u32, buf[at + 4 ..][0..4], word, .big);
    std.mem.writeInt(u32, buf[at + 8 ..][0..4], b.extended_max_seq, .big);
    std.mem.writeInt(u32, buf[at + 12 ..][0..4], b.jitter, .big);
    std.mem.writeInt(u32, buf[at + 16 ..][0..4], b.lsr, .big);
    std.mem.writeInt(u32, buf[at + 20 ..][0..4], b.dlsr, .big);
}

fn getBlock(buf: []const u8, at: usize) ReportBlock {
    const word = std.mem.readInt(u32, buf[at + 4 ..][0..4], .big);
    // The field is 24 bits and signed (RFC 3550 6.4.1).
    var lost: i32 = @intCast(word & 0x00FF_FFFF);
    if (lost >= 0x0080_0000) lost -= 0x0100_0000;
    return .{
        .ssrc = std.mem.readInt(u32, buf[at..][0..4], .big),
        .fraction_lost = @intCast(word >> 24),
        .cumulative_lost = lost,
        .extended_max_seq = std.mem.readInt(u32, buf[at + 8 ..][0..4], .big),
        .jitter = std.mem.readInt(u32, buf[at + 12 ..][0..4], .big),
        .lsr = std.mem.readInt(u32, buf[at + 16 ..][0..4], .big),
        .dlsr = std.mem.readInt(u32, buf[at + 20 ..][0..4], .big),
    };
}

/// Write one SR (28 bytes) plus an optional report block. Returns its length.
pub fn writeSenderReport(buf: []u8, info: SenderInfo, block: ?ReportBlock) ?usize {
    const total: usize = 28 + (if (block != null) @as(usize, 24) else 0);
    if (buf.len < total) return null;

    writeHeader(buf, if (block != null) 1 else 0, pt_sender_report);
    writeLength(buf, total);
    std.mem.writeInt(u32, buf[4..8], info.ssrc, .big);
    std.mem.writeInt(u64, buf[8..16], info.ntp, .big);
    std.mem.writeInt(u32, buf[16..20], info.rtp_ts, .big);
    std.mem.writeInt(u32, buf[20..24], info.packets, .big);
    std.mem.writeInt(u32, buf[24..28], info.octets, .big);
    if (block) |b| putBlock(buf, 28, b);
    return total;
}

/// Write one RR (8 bytes) plus an optional report block. Returns its length.
pub fn writeReceiverReport(buf: []u8, ssrc: u32, block: ?ReportBlock) ?usize {
    const total: usize = 8 + (if (block != null) @as(usize, 24) else 0);
    if (buf.len < total) return null;

    writeHeader(buf, if (block != null) 1 else 0, pt_receiver_report);
    writeLength(buf, total);
    std.mem.writeInt(u32, buf[4..8], ssrc, .big);
    if (block) |b| putBlock(buf, 8, b);
    return total;
}

/// Write an SDES chunk carrying one CNAME item. Returns its length.
pub fn writeSdes(buf: []u8, ssrc: u32, cname: []const u8) ?usize {
    if (cname.len == 0 or cname.len > 255) return null;
    const chunk = 4 + 2 + cname.len + 1;
    const total = 4 + ((chunk + 3) & ~@as(usize, 3));
    if (buf.len < total) return null;

    writeHeader(buf, 1, pt_sdes);
    writeLength(buf, total);
    std.mem.writeInt(u32, buf[4..8], ssrc, .big);
    buf[8] = 1; // CNAME
    buf[9] = @intCast(cname.len);
    @memcpy(buf[10 .. 10 + cname.len], cname);
    buf[10 + cname.len] = 0; // END item
    @memset(buf[11 + cname.len .. total], 0);
    return total;
}

const Chunk = struct {
    pt: u8,
    count: u8,
    body: []const u8,
    next: usize,
};

fn readChunk(pkt: []const u8, at: usize) ?Chunk {
    if (at + 4 > pkt.len) return null;
    if ((pkt[at] >> 6) != 2) return null;
    if ((pkt[at] & 0x20) != 0) return null; // reports never carry padding

    const total = (@as(usize, std.mem.readInt(u16, pkt[at + 2 ..][0..2], .big)) + 1) * 4;
    if (at + total > pkt.len) return null;
    return .{
        .pt = pkt[at + 1],
        .count = pkt[at] & 0x1F,
        .body = pkt[at + 4 .. at + total],
        .next = at + total,
    };
}

/// The first SR in a (compound) packet, if any.
pub fn parseSenderReport(pkt: []const u8) ?SenderInfo {
    var at: usize = 0;
    while (readChunk(pkt, at)) |c| {
        if (c.pt == pt_sender_report and c.body.len >= 24) {
            return .{
                .ssrc = std.mem.readInt(u32, c.body[0..4], .big),
                .ntp = std.mem.readInt(u64, c.body[4..12], .big),
                .rtp_ts = std.mem.readInt(u32, c.body[12..16], .big),
                .packets = std.mem.readInt(u32, c.body[16..20], .big),
                .octets = std.mem.readInt(u32, c.body[20..24], .big),
            };
        }
        at = c.next;
    }
    return null;
}

/// The report block a packet carries about `for_ssrc`, if any.
pub fn findBlock(pkt: []const u8, for_ssrc: u32) ?ReportBlock {
    var at: usize = 0;
    while (readChunk(pkt, at)) |c| {
        const first: usize = switch (c.pt) {
            pt_sender_report => 24, // SSRC + sender info, then the blocks
            pt_receiver_report => 4, // SSRC, then the blocks
            else => 0,
        };
        if (first > 0 and c.body.len >= first) {
            var i: usize = 0;
            while (i < c.count and first + (i + 1) * 24 <= c.body.len) : (i += 1) {
                const b = getBlock(c.body, first + i * 24);
                if (b.ssrc == for_ssrc) return b;
            }
        }
        at = c.next;
    }
    return null;
}

/// The stats shown in `s status`.
pub const Stats = struct {
    received: u32 = 0,
    expected: u32 = 0,
    lost: i32 = 0,
    jitter_us: u32 = 0,
    rtt_us: ?u32 = null,
};

/// Our outbound stream, as the SRs report it.
pub const Sender = struct {
    ssrc: u32,
    packets: u32 = 0,
    octets: u32 = 0,
    rtp_ts: u32 = 0,
    /// RFC 3550 sends an SR when RTP went out since the last report, an RR
    /// otherwise.
    sent_since_report: bool = false,
    /// Middle 32 bits of our last SR, so an echoed LSR can be matched.
    last_sr_mid: u32 = 0,

    pub fn note(self: *Sender, payload_len: usize, rtp_ts: u32) void {
        self.packets +%= 1;
        self.octets +%= @truncate(payload_len);
        self.rtp_ts = rtp_ts;
        self.sent_since_report = true;
    }
};

/// Our view of the peer's stream: sequence accounting, jitter and the last SR
/// it sent us.
pub const Receiver = struct {
    /// RTP clock of the negotiated codec, for jitter in microseconds.
    clock: u32 = 8000,
    peer_ssrc: u32 = 0,
    max_seq: u16 = 0,
    base_seq: u16 = 0,
    cycles: u32 = 0,
    started: bool = false,
    received: u32 = 0,
    expected_prior: u32 = 0,
    received_prior: u32 = 0,
    /// RFC 3550 A.8: jitter in timestamp units, scaled by 16.
    jitter: i64 = 0,
    prev_transit: u32 = 0,
    has_transit: bool = false,
    /// The peer's last SR, echoed back in the LSR/DLSR fields of our report.
    last_sr_mid: u32 = 0,
    last_sr_at_ms: u64 = 0,
    rtt_us: ?u32 = null,

    /// One received RTP packet.
    pub fn observe(self: *Receiver, ssrc: u32, seq: u16, ts: u32, arrival_ms: u64) void {
        if (ssrc != self.peer_ssrc) {
            if (self.peer_ssrc == 0) {
                self.peer_ssrc = ssrc;
            } else {
                // A different stream: the peer restarted.
                self.peer_ssrc = ssrc;
                self.started = true;
                self.resetStream(seq);
            }
        }
        if (!self.started) {
            self.started = true;
            self.resetStream(seq);
        } else {
            self.countSequence(seq);
        }
        self.observeJitter(ts, arrival_ms);
    }

    fn resetStream(self: *Receiver, seq: u16) void {
        self.base_seq = seq;
        self.max_seq = seq;
        self.cycles = 0;
        self.received = 1;
        self.expected_prior = 0;
        self.received_prior = 0;
        self.jitter = 0;
        self.has_transit = false;
    }

    /// RFC 3550 A.1: count a packet, skipping duplicates and following the
    /// sequence past a wrap.
    fn countSequence(self: *Receiver, seq: u16) void {
        const delta = seq -% self.max_seq;
        if (delta == 0) {
            // A duplicate: neither new nor lost.
        } else if (delta < 3000) {
            if (seq < self.max_seq) self.cycles +%= 1; // wrapped past 65535
            self.max_seq = seq;
            self.received +%= 1;
        } else if (self.max_seq -% seq < 3000) {
            // Reordered or very late: count it, but keep the highest seen.
            self.received +%= 1;
        } else {
            // More than 3000 packets away either way: the sender restarted.
            self.resetStream(seq);
        }
    }

    /// RFC 3550 A.8: the smoothed interarrival jitter, scaled by 16.
    fn observeJitter(self: *Receiver, ts: u32, arrival_ms: u64) void {
        const clock: u64 = if (self.clock == 0) 8000 else self.clock;
        const arrival: u32 = @truncate(arrival_ms * clock / 1000);
        const transit = arrival -% ts;

        if (self.has_transit) {
            const d: i32 = @bitCast(transit -% self.prev_transit);
            const magnitude: i64 = if (d < 0) -@as(i64, d) else @as(i64, d);
            self.jitter += magnitude - ((self.jitter + 8) >> 4);
            if (self.jitter < 0) self.jitter = 0;
        }
        self.prev_transit = transit;
        self.has_transit = true;
    }

    /// The peer's SR: its SSRC and the timestamp we echo in the report.
    pub fn noteSenderReport(self: *Receiver, sr: SenderInfo, arrival_ms: u64) void {
        self.peer_ssrc = sr.ssrc;
        self.last_sr_mid = @truncate(sr.ntp >> 16);
        self.last_sr_at_ms = arrival_ms;
    }

    fn extendedMax(self: *const Receiver) u32 {
        return (self.cycles << 16) | @as(u32, self.max_seq);
    }

    fn expected(self: *const Receiver) u32 {
        return self.extendedMax() -% @as(u32, self.base_seq) +% 1;
    }

    /// The report block for our next report. Moves the "since the last
    /// report" counters on, so calling it twice reports different figures.
    pub fn reportBlock(self: *Receiver, now_ms: u64) ReportBlock {
        const total = self.expected();
        const lost: i64 = @as(i64, total) - @as(i64, self.received);

        const expected_since = total -% self.expected_prior;
        const received_since = self.received -% self.received_prior;
        const lost_since: i64 = @as(i64, expected_since) - @as(i64, received_since);
        const fraction: u8 = if (expected_since == 0 or lost_since <= 0)
            0
        else
            @intCast(@min(@divTrunc(lost_since * 256, @as(i64, expected_since)), 255));

        self.expected_prior = total;
        self.received_prior = self.received;

        return .{
            .ssrc = self.peer_ssrc,
            .fraction_lost = fraction,
            .cumulative_lost = @intCast(std.math.clamp(lost, -8_388_608, 8_388_607)),
            .extended_max_seq = self.extendedMax(),
            .jitter = @intCast(@min(self.jitter >> 4, std.math.maxInt(u32))),
            .lsr = self.last_sr_mid,
            .dlsr = if (self.last_sr_mid == 0) 0 else delayUnits(now_ms -| self.last_sr_at_ms),
        };
    }

    pub fn stats(self: *const Receiver) Stats {
        const total = if (self.started) self.expected() else 0;
        const lost: i64 = @as(i64, total) - @as(i64, self.received);
        return .{
            .received = self.received,
            .expected = total,
            .lost = @intCast(std.math.clamp(lost, -8_388_608, 8_388_607)),
            .jitter_us = self.jitterUs(),
            .rtt_us = self.rtt_us,
        };
    }

    fn jitterUs(self: *const Receiver) u32 {
        const clock: u64 = if (self.clock == 0) 8000 else self.clock;
        const units: u64 = @intCast(self.jitter >> 4);
        return @intCast(@min(units * std.time.us_per_s / clock, std.math.maxInt(u32)));
    }
};

test "sender report round trip" {
    var buf: [128]u8 = undefined;
    const block = ReportBlock{
        .ssrc = 0x11223344,
        .fraction_lost = 7,
        .cumulative_lost = -2,
        .extended_max_seq = 70000,
        .jitter = 480,
        .lsr = 0xAABBCCDD,
        .dlsr = 6554,
    };
    const info = SenderInfo{
        .ssrc = 0xDEADBEEF,
        .ntp = 0x1234567890ABCDEF,
        .rtp_ts = 1600,
        .packets = 500,
        .octets = 80000,
    };

    const n = writeSenderReport(&buf, info, block).?;
    try std.testing.expectEqual(@as(usize, 52), n);
    try std.testing.expectEqual(@as(u8, pt_sender_report), buf[1]);
    try std.testing.expectEqual(@as(u8, 1), buf[0] & 0x1F);

    const sr = parseSenderReport(buf[0..n]).?;
    try std.testing.expectEqual(info.ssrc, sr.ssrc);
    try std.testing.expectEqual(info.ntp, sr.ntp);
    try std.testing.expectEqual(info.rtp_ts, sr.rtp_ts);
    try std.testing.expectEqual(info.packets, sr.packets);
    try std.testing.expectEqual(info.octets, sr.octets);

    const got = findBlock(buf[0..n], 0x11223344).?;
    try std.testing.expectEqual(@as(u8, 7), got.fraction_lost);
    try std.testing.expectEqual(@as(i32, -2), got.cumulative_lost);
    try std.testing.expectEqual(@as(u32, 70000), got.extended_max_seq);
    try std.testing.expectEqual(@as(u32, 480), got.jitter);
    try std.testing.expectEqual(@as(u32, 0xAABBCCDD), got.lsr);
    try std.testing.expectEqual(@as(u32, 6554), got.dlsr);
}

test "a compound packet carries the report and the cname" {
    var buf: [128]u8 = undefined;
    const n = writeReceiverReport(&buf, 0x0F0F0F0F, null).?;
    try std.testing.expectEqual(@as(usize, 8), n);
    const m = writeSdes(buf[n..], 0x0F0F0F0F, "phone").?;
    try std.testing.expectEqual(@as(usize, 16), m);
    try std.testing.expectEqual(@as(usize, 24), n + m);
    try std.testing.expectEqual(@as(u8, pt_sdes), buf[n + 1]);
    try std.testing.expectEqual(@as(u8, 1), buf[n + 8]); // CNAME item
    try std.testing.expectEqual(@as(u8, 5), buf[n + 9]);
    try std.testing.expectEqualStrings("phone", buf[n + 10 .. n + 15]);
    try std.testing.expectEqual(@as(u8, 0), buf[n + 15]); // END, padded
    try std.testing.expectEqual(@as(?ReportBlock, null), findBlock(buf[0 .. n + m], 1));
}

test "reports count loss and jitter" {
    var rx = Receiver{ .clock = 8000 };
    // Arrivals 0, 25, 40 and 65 ms apart: nothing like the 20 ms they claim.
    for ([_]u64{ 0, 25, 40, 65 }, 0..) |ms, i| {
        rx.observe(0xFEEDFACE, @intCast(i + 1), @as(u32, @intCast(i)) * 160, ms);
    }

    const stats = rx.stats();
    try std.testing.expectEqual(@as(u32, 4), stats.received);
    try std.testing.expectEqual(@as(u32, 4), stats.expected);
    try std.testing.expectEqual(@as(i32, 0), stats.lost);
    try std.testing.expectEqual(@as(u32, 875), stats.jitter_us);
}

test "a gap between sequence numbers is reported as loss" {
    var rx = Receiver{ .clock = 8000 };
    var ms: u64 = 0;
    for ([_]u16{ 1, 2, 4, 5 }, 0..) |seq, i| {
        rx.observe(0x01020304, seq, @as(u32, @intCast(i)) * 160, ms);
        ms += 20;
    }

    const block = rx.reportBlock(ms);
    try std.testing.expectEqual(@as(u32, 0x01020304), block.ssrc);
    try std.testing.expectEqual(@as(u32, 5), block.extended_max_seq);
    try std.testing.expectEqual(@as(i32, 1), block.cumulative_lost);
    try std.testing.expectEqual(@as(u8, 51), block.fraction_lost); // 256 * 1 / 5

    // The next report only covers what arrived since this one.
    const next = rx.reportBlock(ms + 5000);
    try std.testing.expectEqual(@as(u8, 0), next.fraction_lost);
    try std.testing.expectEqual(@as(i32, 1), next.cumulative_lost);
}

test "a sequence wrap is not loss" {
    var rx = Receiver{ .clock = 8000 };
    var ms: u64 = 0;
    for ([_]u16{ 65534, 65535, 0, 1 }, 0..) |seq, i| {
        rx.observe(0xAA, seq, @as(u32, @intCast(i)) * 160, ms);
        ms += 20;
    }

    const block = rx.reportBlock(ms);
    try std.testing.expectEqual(@as(u32, 65537), block.extended_max_seq);
    try std.testing.expectEqual(@as(i32, 0), block.cumulative_lost);
}

test "late and duplicate packets are not loss" {
    var rx = Receiver{ .clock = 8000 };
    rx.observe(7, 100, 0, 0);
    rx.observe(7, 102, 320, 40);
    rx.observe(7, 101, 160, 20);
    rx.observe(7, 102, 320, 60);

    const stats = rx.stats();
    try std.testing.expectEqual(@as(u32, 3), stats.received);
    try std.testing.expectEqual(@as(u32, 3), stats.expected);
    try std.testing.expectEqual(@as(i32, 0), stats.lost);
}

test "a sender restart resets the counters" {
    var rx = Receiver{ .clock = 8000 };
    rx.observe(9, 10, 0, 0);
    rx.observe(9, 11, 160, 20);
    rx.observe(9, 40000, 0, 0);

    const stats = rx.stats();
    try std.testing.expectEqual(@as(u32, 1), stats.received);
    try std.testing.expectEqual(@as(u32, 1), stats.expected);
    try std.testing.expectEqual(@as(i32, 0), stats.lost);
}

test "ntp timestamps agree with the middle bits in the reports" {
    const t: i64 = 1_700_000_000_500;
    const stamp = ntpStamp(t);
    try std.testing.expectEqual(@as(u64, 1_700_000_000 + 2208988800), stamp >> 32);
    try std.testing.expectEqual(ntpMid(t), @as(u32, @truncate(stamp >> 16)));
}

test "round trip time comes from the report block" {
    const sent_at: i64 = 1_700_000_000_000;
    const lsr = ntpMid(sent_at);

    // The peer answered at once and its reply reached us 250 ms after the SR.
    try std.testing.expectEqual(@as(u32, 250_000), roundTrip(lsr, 0, sent_at + 250));

    // It waited 100 ms before answering: 150 ms on the wire.
    const rtt = roundTrip(lsr, delayUnits(100), sent_at + 250);
    try std.testing.expect(rtt >= 149_500 and rtt <= 150_500);
}

test "malformed reports are rejected" {
    try std.testing.expectEqual(@as(?SenderInfo, null), parseSenderReport(&[_]u8{}));

    // A version 1 packet is not RTCP.
    var old = [_]u8{0} ** 32;
    old[0] = 0x40;
    old[1] = pt_sender_report;
    old[3] = 6;
    try std.testing.expectEqual(@as(?SenderInfo, null), parseSenderReport(&old));

    // A length that runs past the datagram.
    var short = [_]u8{ 0x80, pt_sender_report, 0, 40, 0, 0, 0, 0 };
    try std.testing.expectEqual(@as(?SenderInfo, null), parseSenderReport(&short));

    // An RTP packet is not RTCP.
    var media = [_]u8{ 0x80, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectEqual(@as(?ReportBlock, null), findBlock(&media, 1));
}
