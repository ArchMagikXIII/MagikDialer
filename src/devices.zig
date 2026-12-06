//! Audio device discovery for the panel's Setup tab.
//!
//! Devices are named the way `parec`/`pacat` want them: PulseAudio or
//! PipeWire-Pulse node names. `pactl` is asked for the long listing so each
//! name comes with a human description. When `pactl` is missing, or no sound
//! server is running, both lists come back empty and the panel falls back to
//! typing a name.

const std = @import("std");

pub const Device = struct {
    /// The string `audio.capture_device`/`audio.playback_device` stores.
    name: []const u8,
    /// Something readable for the picker (`Monitor of ...`, `USB Headset`).
    description: []const u8,
};

pub const List = struct {
    arena: std.heap.ArenaAllocator,
    items: []const Device = &.{},

    pub fn deinit(self: *List) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Capture devices (microphones, monitors) or playback devices (sinks).
pub fn detect(allocator: std.mem.Allocator, capture: bool) List {
    var out = List{ .arena = std.heap.ArenaAllocator.init(allocator) };
    const argv: []const []const u8 = if (capture)
        &.{ "pactl", "list", "sources" }
    else
        &.{ "pactl", "list", "sinks" };

    const result = std.process.Child.run(.{
        .allocator = allocator,
        .argv = argv,
        .max_output_bytes = 1 << 20,
    }) catch return out;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    const ok = switch (result.term) {
        .Exited => |code| code == 0,
        else => false,
    };
    if (!ok) return out;
    out.items = parse(out.arena.allocator(), result.stdout) catch return out;
    return out;
}

/// Names and descriptions out of `pactl list sources|sinks`. Each block ends
/// at a blank line, which is also where a description has been read.
pub fn parse(allocator: std.mem.Allocator, text: []const u8) ![]Device {
    var list = std.ArrayList(Device).init(allocator);
    var name: ?[]const u8 = null;
    var description: ?[]const u8 = null;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (trimmed.len == 0) {
            if (name) |n| try append(allocator, &list, n, description);
            name = null;
            description = null;
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "Name: ")) {
            name = trimmed["Name: ".len..];
        } else if (std.mem.startsWith(u8, trimmed, "Description: ")) {
            description = trimmed["Description: ".len..];
        }
    }
    if (name) |n| try append(allocator, &list, n, description);
    return list.toOwnedSlice();
}

fn append(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Device),
    name: []const u8,
    description: ?[]const u8,
) !void {
    if (name.len == 0) return;
    try list.append(.{
        .name = try allocator.dupe(u8, name),
        .description = try allocator.dupe(u8, description orelse name),
    });
}

test "pactl listing becomes devices" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const sample =
        "Source #59\n" ++
        "\tState: SUSPENDED\n" ++
        "\tName: alsa_input.pci-0000_05_00.6.analog-stereo\n" ++
        "\tDescription: Ryzen HD Audio Controller Analog Stereo\n" ++
        "\tDriver: PipeWire\n" ++
        "\n" ++
        "Source #60\n" ++
        "\tName: alsa_output.pci.monitor\n" ++
        "\n";

    const devices = try parse(arena.allocator(), sample);
    try std.testing.expectEqual(@as(usize, 2), devices.len);
    try std.testing.expectEqualStrings("alsa_input.pci-0000_05_00.6.analog-stereo", devices[0].name);
    try std.testing.expectEqualStrings("Ryzen HD Audio Controller Analog Stereo", devices[0].description);
    // A block without a description is still pickable; the name stands in.
    try std.testing.expectEqualStrings("alsa_output.pci.monitor", devices[1].description);

    const empty = try parse(arena.allocator(), "");
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}
