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
    TranscribeFailed,
    OutOfMemory,
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    cfg: *const config.Config,

    pub fn init(allocator: std.mem.Allocator, cfg: *const config.Config) Client {
        return .{ .allocator = allocator, .cfg = cfg };
    }

    /// True when the chat side (summaries) is configured. A local transcriber
    /// needs no key, so this is not the same question as `canTranscribe`.
    pub fn available(self: *const Client) bool {
        return self.cfg.ai.enabled and self.cfg.ai.api_key.len > 0;
    }

    /// True when call audio can be turned into text: either a local command is
    /// set, or there is an API key for `/audio/transcriptions`.
    pub fn canTranscribe(self: *const Client) bool {
        if (!self.cfg.ai.enabled) return false;
        return self.cfg.ai.transcribe_cmd.len > 0 or self.cfg.ai.api_key.len > 0;
    }

    fn endpoint(self: *const Client, suffix: []const u8) ![]u8 {
        const base = std.mem.trimRight(u8, self.cfg.ai.base_url, "/");
        return std.fmt.allocPrint(self.allocator, "{s}{s}", .{ base, suffix });
    }

    /// Transcribe a WAV file: with `ai.transcribe_cmd` locally, otherwise with
    /// the API's speech-to-text model.
    pub fn transcribeWav(self: *Client, wav_path: []const u8) ![]u8 {
        if (!self.cfg.ai.enabled) return Error.Disabled;
        if (self.cfg.ai.transcribe_cmd.len > 0) return self.transcribeLocal(wav_path);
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

    /// Run `ai.transcribe_cmd` and take its stdout as the transcript. Keeping
    /// the model behind a process is what lets a build with no C libraries and
    /// no network still transcribe a call.
    fn transcribeLocal(self: *Client, wav_path: []const u8) ![]u8 {
        var args = try commandArgs(self.allocator, self.cfg.ai.transcribe_cmd, wav_path, self.cfg.ai.language);
        defer freeArgs(self.allocator, &args);
        if (args.items.len == 0) return Error.TranscribeFailed;

        const result = std.process.Child.run(.{
            .allocator = self.allocator,
            .argv = args.items,
            .max_output_bytes = 16 << 20,
        }) catch |e| {
            util.err("cannot run '{s}': {s}", .{ args.items[0], @errorName(e) });
            return Error.TranscribeFailed;
        };
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);

        const ok = switch (result.term) {
            .Exited => |code| code == 0,
            else => false,
        };
        if (!ok) {
            const stderr = std.mem.trim(u8, result.stderr, " \t\r\n");
            util.err("transcriber '{s}' failed{s}{s}", .{
                args.items[0],
                if (stderr.len > 0) ": " else "",
                stderr[0..@min(stderr.len, 300)],
            });
            return Error.TranscribeFailed;
        }

        return self.allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \t\r\n"));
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

/// Split a transcriber command line into arguments. Whitespace separates
/// arguments and double quotes group one that contains spaces; `{wav}` becomes
/// the recording path and `{lang}` the configured language. A command without
/// `{wav}` gets the path appended, so `whisper-cli -m model.bin` works without
/// knowing about the placeholder.
fn commandArgs(
    allocator: std.mem.Allocator,
    cmd: []const u8,
    wav_path: []const u8,
    language: []const u8,
) !std.ArrayList([]u8) {
    var args = std.ArrayList([]u8).init(allocator);
    errdefer freeArgs(allocator, &args);

    var i: usize = 0;
    var saw_wav = false;
    while (i < cmd.len) {
        while (i < cmd.len and std.ascii.isWhitespace(cmd[i])) i += 1;
        if (i >= cmd.len) break;

        var arg = std.ArrayList(u8).init(allocator);
        errdefer arg.deinit();

        var quoted = false;
        while (i < cmd.len) {
            const c = cmd[i];
            if (c == '"') {
                quoted = !quoted;
                i += 1;
                continue;
            }
            if (!quoted and std.ascii.isWhitespace(c)) break;
            if (c == '{') {
                const rest = cmd[i..];
                if (std.mem.startsWith(u8, rest, "{wav}")) {
                    try arg.appendSlice(wav_path);
                    saw_wav = true;
                    i += "{wav}".len;
                    continue;
                }
                if (std.mem.startsWith(u8, rest, "{lang}")) {
                    try arg.appendSlice(language);
                    i += "{lang}".len;
                    continue;
                }
            }
            try arg.append(c);
            i += 1;
        }

        const owned = try arg.toOwnedSlice();
        errdefer allocator.free(owned);
        try args.append(owned);
    }

    if (!saw_wav and args.items.len > 0) {
        const owned = try allocator.dupe(u8, wav_path);
        errdefer allocator.free(owned);
        try args.append(owned);
    }
    return args;
}

fn freeArgs(allocator: std.mem.Allocator, args: *std.ArrayList([]u8)) void {
    for (args.items) |arg| allocator.free(arg);
    args.deinit();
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

test "a transcriber command is split, quoted and substituted" {
    const allocator = std.testing.allocator;
    var args = try commandArgs(allocator, "  whisper-cli -m \"/opt/my models/ggml-base.bin\" -f {wav} -l {lang} -nt ", "/tmp/call.wav", "en");
    defer freeArgs(allocator, &args);
    const want = [_][]const u8{ "whisper-cli", "-m", "/opt/my models/ggml-base.bin", "-f", "/tmp/call.wav", "-l", "en", "-nt" };
    try std.testing.expectEqual(want.len, args.items.len);
    for (want, args.items) |w, got| try std.testing.expectEqualStrings(w, got);
}

test "a transcriber command without {wav} gets the recording appended" {
    const allocator = std.testing.allocator;
    var args = try commandArgs(allocator, "vosk-transcriber -i", "/tmp/call.wav", "en");
    defer freeArgs(allocator, &args);
    try std.testing.expectEqual(@as(usize, 3), args.items.len);
    try std.testing.expectEqualStrings("vosk-transcriber", args.items[0]);
    try std.testing.expectEqualStrings("-i", args.items[1]);
    try std.testing.expectEqualStrings("/tmp/call.wav", args.items[2]);
}

test "local transcription takes the command's stdout" {
    const allocator = std.testing.allocator;
    var cfg = config.Config{
        .allocator = allocator,
        .table = @import("toml.zig").Table.init(allocator),
        .path = try allocator.dupe(u8, "test"),
    };
    defer cfg.deinit();
    cfg.ai.enabled = true;
    cfg.ai.transcribe_cmd = "sh -c \"printf '  hello there  '\"";

    var client = Client.init(allocator, &cfg);
    try std.testing.expect(client.canTranscribe());
    try std.testing.expect(!client.available());
    const text = try client.transcribeWav("/tmp/call.wav");
    defer allocator.free(text);
    try std.testing.expectEqualStrings("hello there", text);
}

test "a failing transcriber is an error, not an empty transcript" {
    const allocator = std.testing.allocator;
    var cfg = config.Config{
        .allocator = allocator,
        .table = @import("toml.zig").Table.init(allocator),
        .path = try allocator.dupe(u8, "test"),
    };
    defer cfg.deinit();
    cfg.ai.enabled = true;

    var client = Client.init(allocator, &cfg);
    cfg.ai.transcribe_cmd = "sh -c \"echo boom >&2; exit 3\"";
    try std.testing.expectError(Error.TranscribeFailed, client.transcribeWav("/tmp/call.wav"));

    cfg.ai.transcribe_cmd = "/nonexistent/voipdialer-transcriber {wav}";
    try std.testing.expectError(Error.TranscribeFailed, client.transcribeWav("/tmp/call.wav"));
}

test "malformed responses are rejected" {
    try std.testing.expectError(Error.UnexpectedResponse, extractChatContent(std.testing.allocator, "{\"choices\":[]}"));
    try std.testing.expectError(Error.UnexpectedResponse, extractChatContent(std.testing.allocator, "not json"));
}
