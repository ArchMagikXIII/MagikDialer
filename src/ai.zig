//! AI call summaries and transcription.
//!
//! Works with any OpenAI-compatible endpoint: `/audio/transcriptions` for
//! speech-to-text and `/chat/completions` for the summary.

const std = @import("std");
const config = @import("config.zig");
const http = @import("http.zig");
const util = @import("util.zig");

pub const Error = error{
    Disabled,
    MissingApiKey,
    ApiError,
    UnexpectedResponse,
    OutOfMemory,
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    cfg: *const config.Config,

    pub fn init(allocator: std.mem.Allocator, cfg: *const config.Config) Client {
        return .{ .allocator = allocator, .cfg = cfg };
    }

    pub fn available(self: *const Client) bool {
        return self.cfg.ai.enabled and self.cfg.ai.api_key.len > 0;
    }

    fn endpoint(self: *const Client, suffix: []const u8) ![]u8 {
        const base = std.mem.trimRight(u8, self.cfg.ai.base_url, "/");
        return std.fmt.allocPrint(self.allocator, "{s}{s}", .{ base, suffix });
    }

    /// Transcribe a WAV file with the configured speech-to-text model.
    pub fn transcribeWav(self: *Client, wav_path: []const u8) ![]u8 {
        if (!self.cfg.ai.enabled) return Error.Disabled;
        if (self.cfg.ai.api_key.len == 0) return Error.MissingApiKey;

        const wav = util.readFileAlloc(self.allocator, wav_path, 64 << 20) catch |e| {
            util.err("cannot read recording {s}: {s}", .{ wav_path, @errorName(e) });
            return e;
        };
        defer self.allocator.free(wav);

        const boundary = try std.fmt.allocPrint(self.allocator, "----voipdialer{s}", .{try randHex(self.allocator, 8)});
        defer self.allocator.free(boundary);

        const parts = [_]http.Part{
            .{ .name = "model", .value = self.cfg.ai.transcribe_model },
            .{ .name = "language", .value = self.cfg.ai.language },
            .{ .name = "response_format", .value = "json" },
        };
        const body = try http.buildMultipart(self.allocator, boundary, &parts, "file", "call.wav", "audio/wav", wav);
        defer self.allocator.free(body);

        const url = try self.endpoint("/audio/transcriptions");
        defer self.allocator.free(url);

        var resp = try http.postMultipart(self.allocator, url, self.cfg.ai.api_key, boundary, body);
        defer resp.deinit(self.allocator);

        if (!resp.ok()) return apiFailure(self.allocator, "transcription", resp);

        const text = try extractTextField(self.allocator, resp.body, "text");
        return text;
    }

    /// Summarise a call transcript.
    pub fn summarizeTranscript(self: *Client, transcript: []const u8, peer: []const u8, duration_s: u32) ![]u8 {
        if (!self.cfg.ai.enabled) return Error.Disabled;
        if (self.cfg.ai.api_key.len == 0) return Error.MissingApiKey;

        const user_prompt = try std.fmt.allocPrint(self.allocator,
            \\Call with: {s}
            \\Duration: {d} seconds
            \\
            \\Transcript:
            \\{s}
        , .{ peer, duration_s, transcript });
        defer self.allocator.free(user_prompt);

        return self.chat(
            "You are a concise call assistant. Summarise the call in 3-6 short bullet points: " ++
                "what was discussed, any decisions, and any follow-up actions. " ++
                "If the transcript is mostly noise or too short, say so plainly. " ++
                "Use plain text, no markdown headers.",
            user_prompt,
        );
    }

    /// Summarise an SMS conversation with one peer.
    pub fn summarizeConversation(self: *Client, peer: []const u8, transcript: []const u8) ![]u8 {
        if (!self.cfg.ai.enabled) return Error.Disabled;
        if (self.cfg.ai.api_key.len == 0) return Error.MissingApiKey;

        const user_prompt = try std.fmt.allocPrint(self.allocator,
            \\Conversation with: {s}
            \\
            \\{s}
        , .{ peer, transcript });
        defer self.allocator.free(user_prompt);

        return self.chat(
            "You summarise text message threads. Give a short recap of what the other person " ++
                "wants, any open questions, and suggested next steps. Plain text, no markdown.",
            user_prompt,
        );
    }

    fn chat(self: *Client, system_prompt: []const u8, user_prompt: []const u8) ![]u8 {
        const Message = struct { role: []const u8, content: []const u8 };
        const Request = struct {
            model: []const u8,
            messages: []const Message,
            temperature: f32,
            max_tokens: u32,
        };

        const messages = [_]Message{
            .{ .role = "system", .content = system_prompt },
            .{ .role = "user", .content = user_prompt },
        };
        const request = Request{
            .model = self.cfg.ai.model,
            .messages = &messages,
            .temperature = 0.2,
            .max_tokens = self.cfg.ai.max_tokens,
        };

        var body = std.ArrayList(u8).init(self.allocator);
        defer body.deinit();
        try std.json.stringify(request, .{}, body.writer());

        const url = try self.endpoint("/chat/completions");
        defer self.allocator.free(url);

        var resp = try http.postJson(self.allocator, url, self.cfg.ai.api_key, body.items);
        defer resp.deinit(self.allocator);

        if (!resp.ok()) return apiFailure(self.allocator, "summary", resp);
        return extractChatContent(self.allocator, resp.body);
    }
};

fn randHex(allocator: std.mem.Allocator, bytes: usize) ![]u8 {
    return util.randomHex(allocator, bytes);
}

fn apiFailure(allocator: std.mem.Allocator, what: []const u8, resp: http.Response) Error {
    var message: []const u8 = "";
    if (std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{})) |parsed| {
        defer parsed.deinit();
        if (parsed.value == .object) {
            if (parsed.value.object.get("error")) |err_val| {
                if (err_val == .object) {
                    if (err_val.object.get("message")) |m| {
                        if (m == .string) message = m.string;
                    }
                } else if (err_val == .string) message = err_val.string;
            }
        }
        util.err("AI {s} failed with HTTP {d}: {s}", .{ what, resp.status, message });
    } else |_| {
        util.err("AI {s} failed with HTTP {d}", .{ what, resp.status });
        if (resp.body.len > 0) util.err("response: {s}", .{resp.body[0..@min(resp.body.len, 400)]});
    }
    return Error.ApiError;
}

/// Pull `choices[0].message.content` out of a chat completion.
pub fn extractChatContent(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return Error.UnexpectedResponse;
    defer parsed.deinit();

    if (parsed.value != .object) return Error.UnexpectedResponse;
    const choices = parsed.value.object.get("choices") orelse return Error.UnexpectedResponse;
    if (choices != .array or choices.array.items.len == 0) return Error.UnexpectedResponse;
    const first = choices.array.items[0];
    if (first != .object) return Error.UnexpectedResponse;
    const message = first.object.get("message") orelse return Error.UnexpectedResponse;
    if (message != .object) return Error.UnexpectedResponse;
    const content = message.object.get("content") orelse return Error.UnexpectedResponse;
    if (content != .string) return Error.UnexpectedResponse;

    return allocator.dupe(u8, std.mem.trim(u8, content.string, " \t\r\n"));
}

/// Pull a top-level string field such as Whisper's `text`.
pub fn extractTextField(allocator: std.mem.Allocator, body: []const u8, field: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return Error.UnexpectedResponse;
    defer parsed.deinit();
    if (parsed.value != .object) return Error.UnexpectedResponse;
    const value = parsed.value.object.get(field) orelse return Error.UnexpectedResponse;
    if (value != .string) return Error.UnexpectedResponse;
    return allocator.dupe(u8, std.mem.trim(u8, value.string, " \t\r\n"));
}

/// Format messages for a summary prompt.
pub fn formatTranscript(
    allocator: std.mem.Allocator,
    entries: []const struct { direction: []const u8, body: []const u8, ts_ms: i64 },
) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    for (entries) |e| {
        try out.writer().print("[{s}] {s}\n", .{ if (e.direction[0] == 'i') "them" else "me", e.body });
    }
    return out.toOwnedSlice();
}

test "extract chat content" {
    const body =
        \\{"choices":[{"index":0,"message":{"role":"assistant","content":"- point one\n- point two"}}]}
    ;
    const content = try extractChatContent(std.testing.allocator, body);
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("- point one\n- point two", content);
}

test "extract transcription text" {
    const body = "{\"text\":\"  hello there  \"}";
    const text = try extractTextField(std.testing.allocator, body, "text");
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("hello there", text);
}

test "malformed responses are rejected" {
    try std.testing.expectError(Error.UnexpectedResponse, extractChatContent(std.testing.allocator, "{\"choices\":[]}"));
    try std.testing.expectError(Error.UnexpectedResponse, extractChatContent(std.testing.allocator, "not json"));
}
