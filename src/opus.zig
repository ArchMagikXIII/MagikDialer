//! Runtime binding to libopus. Loaded with dlopen so building the dialer
//! never requires libopus; if it is missing, Opus calls simply fail.

const std = @import("std");

pub const Error = error{
    LibraryNotFound,
    SymbolNotFound,
    CreateFailed,
    EncodeFailed,
    DecodeFailed,
};

/// 20 ms mono, 16 kHz.
pub const sample_rate = 16000;
pub const samples_per_frame = 320;
pub const application_voip = 2048;

pub const Lib = struct {
    dyn: std.DynLib,
    enc_create: *const fn (i32, i32, i32, *i32) callconv(.c) ?*anyopaque,
    enc_destroy: *const fn (?*anyopaque) callconv(.c) void,
    enc_encode: *const fn (?*anyopaque, [*]const i16, i32, [*]u8, i32) callconv(.c) i32,
    dec_create: *const fn (i32, i32, *i32) callconv(.c) ?*anyopaque,
    dec_destroy: *const fn (?*anyopaque) callconv(.c) void,
    dec_decode: *const fn (?*anyopaque, [*]const u8, i32, [*]i16, i32, i32) callconv(.c) i32,

    pub fn load() Error!Lib {
        const candidates = [_][]const u8{ "libopus.so.0", "libopus.so", "libopus.dylib", "libopus.0.dylib", "opus.dll" };
        for (candidates) |name| {
            const dyn = std.DynLib.open(name) catch continue;

            var lib: Lib = undefined;
            lib.dyn = dyn;
            lib.enc_create = lib.dyn.lookup(*const fn (i32, i32, i32, *i32) callconv(.c) ?*anyopaque, "opus_encoder_create") orelse {
                lib.dyn.close();
                return Error.SymbolNotFound;
            };
            lib.enc_destroy = lib.dyn.lookup(*const fn (?*anyopaque) callconv(.c) void, "opus_encoder_destroy") orelse {
                lib.dyn.close();
                return Error.SymbolNotFound;
            };
            lib.enc_encode = lib.dyn.lookup(*const fn (?*anyopaque, [*]const i16, i32, [*]u8, i32) callconv(.c) i32, "opus_encode") orelse {
                lib.dyn.close();
                return Error.SymbolNotFound;
            };
            lib.dec_create = lib.dyn.lookup(*const fn (i32, i32, *i32) callconv(.c) ?*anyopaque, "opus_decoder_create") orelse {
                lib.dyn.close();
                return Error.SymbolNotFound;
            };
            lib.dec_destroy = lib.dyn.lookup(*const fn (?*anyopaque) callconv(.c) void, "opus_decoder_destroy") orelse {
                lib.dyn.close();
                return Error.SymbolNotFound;
            };
            lib.dec_decode = lib.dyn.lookup(*const fn (?*anyopaque, [*]const u8, i32, [*]i16, i32, i32) callconv(.c) i32, "opus_decode") orelse {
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
        var err: i32 = 0;
        const state = lib.enc_create(sample_rate, 1, application_voip, &err) orelse return Error.CreateFailed;
        if (err != 0) return Error.CreateFailed;
        return .{ .lib = lib, .state = state };
    }

    pub fn encode(self: *Encoder, pcm: []const i16, out: []u8) Error![]const u8 {
        if (pcm.len < samples_per_frame) return Error.EncodeFailed;
        const n = self.lib.enc_encode(self.state, pcm.ptr, samples_per_frame, out.ptr, @intCast(out.len));
        if (n < 0) return Error.EncodeFailed;
        return out[0..@intCast(n)];
    }

    pub fn deinit(self: *Encoder) void {
        self.lib.enc_destroy(self.state);
    }
};

pub const Decoder = struct {
    lib: *Lib,
    state: *anyopaque,

    pub fn init(lib: *Lib) Error!Decoder {
        var err: i32 = 0;
        const state = lib.dec_create(sample_rate, 1, &err) orelse return Error.CreateFailed;
        if (err != 0) return Error.CreateFailed;
        return .{ .lib = lib, .state = state };
    }

    pub fn decode(self: *Decoder, payload: []const u8, out: []i16) Error![]const i16 {
        if (out.len < samples_per_frame) return Error.DecodeFailed;
        const n = self.lib.dec_decode(self.state, payload.ptr, @intCast(payload.len), out.ptr, @intCast(samples_per_frame), 0);
        if (n < 0) return Error.DecodeFailed;
        return out[0..@intCast(n)];
    }

    pub fn deinit(self: *Decoder) void {
        self.lib.dec_destroy(self.state);
    }
};
