//! Runtime binding to spandsp's ITU-blessed G.722 implementation. Loaded with
//! dlopen; G.722 is simply unavailable when libspandsp is not installed.

const std = @import("std");

pub const Error = error{
    LibraryNotFound,
    SymbolNotFound,
    CreateFailed,
    EncodeFailed,
    DecodeFailed,
};

/// Use spandsp's 8 kHz narrowband interworking mode, matching our audio
/// pipeline (8 kHz in, 8 kHz out, still valid G.722 on the wire).
pub const G722_SAMPLE_RATE_8000: i32 = 0x0001;
/// RFC 3551 octet packing (two 4-bit codewords per byte). spandsp's default
/// is an internal unpacked layout, which is not what SIP sends on the wire.
pub const G722_PACKED: i32 = 0x0002;
pub const bit_rate: i32 = 64000;
pub const sample_rate = 8000;
pub const samples_per_frame = 160;

pub const Lib = struct {
    dyn: std.DynLib,
    enc_init: *const fn (?*anyopaque, i32, i32) callconv(.c) ?*anyopaque,
    enc_free: *const fn (?*anyopaque) callconv(.c) i32,
    enc_encode: *const fn (?*anyopaque, [*]u8, [*]const i16, i32) callconv(.c) i32,
    dec_init: *const fn (?*anyopaque, i32, i32) callconv(.c) ?*anyopaque,
    dec_free: *const fn (?*anyopaque) callconv(.c) i32,
    dec_decode: *const fn (?*anyopaque, [*]i16, [*]const u8, i32) callconv(.c) i32,

    pub fn load() Error!Lib {
        const candidates = [_][]const u8{ "libspandsp.so.4", "libspandsp.so", "libspandsp.dylib", "spandsp-2.dll", "libspandsp.dll" };
        for (candidates) |name| {
            const dyn = std.DynLib.open(name) catch continue;

            var lib: Lib = undefined;
            lib.dyn = dyn;
            lib.enc_init = lib.dyn.lookup(*const fn (?*anyopaque, i32, i32) callconv(.c) ?*anyopaque, "g722_encode_init") orelse {
                lib.dyn.close();
                return Error.SymbolNotFound;
            };
            lib.enc_free = lib.dyn.lookup(*const fn (?*anyopaque) callconv(.c) i32, "g722_encode_free") orelse {
                lib.dyn.close();
                return Error.SymbolNotFound;
            };
            lib.enc_encode = lib.dyn.lookup(*const fn (?*anyopaque, [*]u8, [*]const i16, i32) callconv(.c) i32, "g722_encode") orelse {
                lib.dyn.close();
                return Error.SymbolNotFound;
            };
            lib.dec_init = lib.dyn.lookup(*const fn (?*anyopaque, i32, i32) callconv(.c) ?*anyopaque, "g722_decode_init") orelse {
                lib.dyn.close();
                return Error.SymbolNotFound;
            };
            lib.dec_free = lib.dyn.lookup(*const fn (?*anyopaque) callconv(.c) i32, "g722_decode_free") orelse {
                lib.dyn.close();
                return Error.SymbolNotFound;
            };
            lib.dec_decode = lib.dyn.lookup(*const fn (?*anyopaque, [*]i16, [*]const u8, i32) callconv(.c) i32, "g722_decode") orelse {
                lib.dyn.close();
                return Error.SymbolNotFound;
            };
            return lib;
        }
        return Error.LibraryNotFound;
    }

    pub fn close(self: *Lib) void {
        self.dyn.close();
    }
};

pub const Encoder = struct {
    lib: *Lib,
    state: *anyopaque,

    pub fn init(lib: *Lib) Error!Encoder {
        const state = lib.enc_init(null, bit_rate, G722_SAMPLE_RATE_8000 | G722_PACKED) orelse return Error.CreateFailed;
        return .{ .lib = lib, .state = state };
    }

    pub fn encode(self: *Encoder, pcm: []const i16, out: []u8) Error![]const u8 {
        if (pcm.len < samples_per_frame) return Error.EncodeFailed;
        const n = self.lib.enc_encode(self.state, out.ptr, pcm.ptr, samples_per_frame);
        if (n <= 0) return Error.EncodeFailed;
        return out[0..@intCast(n)];
    }

    pub fn deinit(self: *Encoder) void {
        _ = self.lib.enc_free(self.state);
    }
};

pub const Decoder = struct {
    lib: *Lib,
    state: *anyopaque,

    pub fn init(lib: *Lib) Error!Decoder {
        const state = lib.dec_init(null, bit_rate, G722_SAMPLE_RATE_8000 | G722_PACKED) orelse return Error.CreateFailed;
        return .{ .lib = lib, .state = state };
    }

    pub fn decode(self: *Decoder, payload: []const u8, out: []i16) Error![]const i16 {
        if (payload.len == 0) return Error.DecodeFailed;
        const n = self.lib.dec_decode(self.state, out.ptr, payload.ptr, @intCast(payload.len));
        if (n <= 0) return Error.DecodeFailed;
        return out[0..@intCast(n)];
    }

    pub fn deinit(self: *Decoder) void {
        _ = self.lib.dec_free(self.state);
    }
};
