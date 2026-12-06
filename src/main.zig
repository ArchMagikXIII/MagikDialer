const std = @import("std");
const cli = @import("cli.zig");
const util = @import("util.zig");

pub fn main() void {
    // The process is short-lived and owns everything until exit; an arena keeps
    // shutdown paths simple even with the stdin reader thread still running.
    //
    // Every thread allocates through this one arena - the socket reader, the
    // caller, the audio and video threads - and ArenaAllocator keeps its bump
    // pointer without a lock, so two threads allocating at the same moment can
    // be handed the same bytes. That surfaced as an "overlapping copy" abort in
    // the panel suite, where the dialer child died mid-call. The lock makes the
    // arena safe to share; the arena itself still never frees until exit.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    var shared = std.heap.ThreadSafeAllocator{ .child_allocator = arena.allocator() };
    const allocator = shared.allocator();

    const code = cli.run(allocator) catch |e| {
        util.err("fatal: {s}", .{@errorName(e)});
        std.process.exit(1);
    };
    std.process.exit(code);
}

test {
    _ = @import("g711.zig");
    _ = @import("rtp.zig");
    _ = @import("rtcp.zig");
    _ = @import("sdp.zig");
    _ = @import("util.zig");
    _ = @import("toml.zig");
    _ = @import("sip.zig");
    _ = @import("config.zig");
    _ = @import("store.zig");
    _ = @import("http.zig");
    _ = @import("contacts.zig");
    _ = @import("ai.zig");
    _ = @import("audio.zig");
    _ = @import("g722.zig");
    _ = @import("opus.zig");
    _ = @import("codec.zig");
    _ = @import("transport.zig");
    _ = @import("video.zig");
    _ = @import("endpoint.zig");
    _ = @import("cli.zig");
    _ = @import("settings.zig");
    _ = @import("devices.zig");
    _ = @import("panel.zig");
}
