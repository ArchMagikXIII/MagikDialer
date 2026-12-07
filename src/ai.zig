//! AI call summaries and transcription.
//!
//! Works with any OpenAI-compatible endpoint: `/audio/transcriptions` for
//! speech-to-text and `/chat/completions` for the summary.

const std = @import("std");
const builtin = @import("builtin");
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

        const limit_s = self.cfg.ai.transcribe_timeout_secs;
        const result = runCommand(self.allocator, args.items, limit_s) catch |e| {
            util.err("cannot run '{s}': {s}", .{ args.items[0], @errorName(e) });
            return Error.TranscribeFailed;
        };
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);

        if (result.timed_out) {
            util.err("transcriber '{s}' was stopped after {d}s (ai.transcribe_timeout_secs)", .{ args.items[0], limit_s });
            return Error.TranscribeFailed;
        }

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

/// The most a transcriber may print on stdout or on stderr: enough for an
/// hour of speech, not enough to exhaust memory on a runaway loop.
const max_output_bytes = 16 << 20;

/// How long a transcriber that ignores SIGTERM gets before SIGKILL. It is for
/// a wrapper that swallows the first signal, not for a model doing real work.
const kill_grace_ns = 1 * std.time.ns_per_s;

const Run = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,
    /// The deadline passed and the process was signalled; `term` still says
    /// how it ended.
    timed_out: bool = false,
};

/// Run `argv` and collect its output, stopping it once it has run for
/// `limit_s` seconds (0 waits forever). `Child.run` has no deadline, so the
/// wait is done here: this thread reads the pipes while a watchdog thread
/// sends SIGTERM (SIGKILL after `kill_grace_ns`) when the deadline comes first.
/// The watchdog never reaps, and the child is only reaped after the watchdog
/// has been joined, so a signal can never land on a reused pid.
fn runCommand(allocator: std.mem.Allocator, argv: []const []const u8, limit_s: u32) !Run {
    var child = std.process.Child.init(argv, allocator);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    try child.spawn();
    errdefer _ = child.kill() catch {};

    var guard = Guard{ .child = &child, .timeout_ns = @as(u64, limit_s) * std.time.ns_per_s };
    if (limit_s > 0) guard.start();
    // Runs before `child.kill` above and before `child.wait` below: the pid
    // stays ours until the watchdog has stopped.
    defer guard.stop();

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var errors: std.ArrayListUnmanaged(u8) = .empty;
    errdefer errors.deinit(allocator);

    // The pipes reach EOF when the child is gone, whether it exited or was
    // killed, and the timeout is what guarantees it does not run forever.
    try child.collectOutput(allocator, &out, &errors, max_output_bytes);
    guard.stop();

    return .{
        .term = try child.wait(),
        .stdout = try out.toOwnedSlice(allocator),
        .stderr = try errors.toOwnedSlice(allocator),
        .timed_out = guard.timed_out,
    };
}

/// The deadline half of `runCommand`: one thread of `Guard.stop`, one of the
/// watchdog, which signals the child while the other thread reads its pipes.
const Guard = struct {
    child: *std.process.Child,
    timeout_ns: u64,
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    /// Set by the owner once the output is complete; the watchdog must not
    /// signal after that.
    finished: bool = false,
    timed_out: bool = false,
    thread: ?std.Thread = null,

    fn start(self: *Guard) void {
        self.thread = std.Thread.spawn(.{}, Guard.watch, .{self}) catch null;
    }

    /// Called by the owner: the child's output is complete (or the run is
    /// being abandoned), so the deadline no longer matters. Joins the watchdog.
    fn stop(self: *Guard) void {
        self.mutex.lock();
        self.finished = true;
        self.cond.broadcast();
        self.mutex.unlock();
        if (self.thread) |t| {
            self.thread = null;
            t.join();
        }
    }

    fn watch(self: *Guard) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (!self.finished) self.cond.timedWait(&self.mutex, self.timeout_ns) catch {};
        if (self.finished) return;

        self.timed_out = true;
        signalChild(self.child.id, false);
        // A moment to exit on SIGTERM, then the signal nothing can ignore.
        self.cond.timedWait(&self.mutex, kill_grace_ns) catch {};
        if (!self.finished) signalChild(self.child.id, true);
    }
};

/// Stop a child from the watchdog thread. Only signals: reaping belongs to the
/// thread that spawned it.
fn signalChild(id: std.process.Child.Id, force: bool) void {
    if (comptime builtin.os.tag == .windows) {
        std.os.windows.TerminateProcess(id, 1) catch {};
    } else {
        std.posix.kill(id, if (force) std.posix.SIG.KILL else std.posix.SIG.TERM) catch {};
    }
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

test "a transcriber that outlives the deadline is stopped" {
    const allocator = std.testing.allocator;
    // `exec` so the shell becomes the process holding the pipes: a shell that
    // forks would leave the pipe open and hide the timeout.
    const started = util.monoMs();
    const result = try runCommand(allocator, &.{ "sh", "-c", "exec sleep 30" }, 1);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expect(result.timed_out);
    try std.testing.expect(util.monoMs() - started < 5 * std.time.ms_per_s);
}

test "a transcriber that ignores SIGTERM is killed" {
    const allocator = std.testing.allocator;
    const started = util.monoMs();
    const result = try runCommand(allocator, &.{ "sh", "-c", "trap '' TERM; exec sleep 30" }, 1);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expect(result.timed_out);
    try std.testing.expect(util.monoMs() - started < 10 * std.time.ms_per_s);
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
