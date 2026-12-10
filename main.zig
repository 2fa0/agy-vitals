const std = @import("std");
const builtin = @import("builtin");
const common = @import("desktop-panel/native/common.zig");
const settings = @import("desktop-panel/native/settings.zig");
const Allocator = std.mem.Allocator;

/// Single source of truth: the repository root VERSION file.
const version = std.mem.trim(u8, @embedFile("VERSION"), " \t\r\n");
extern "c" fn sqlite3_open_v2([*:0]const u8, *?*anyopaque, c_int, ?[*:0]const u8) c_int;
extern "c" fn sqlite3_close(?*anyopaque) c_int;
extern "c" fn sqlite3_errcode(?*anyopaque) c_int;
extern "c" fn sqlite3_prepare_v2(?*anyopaque, [*:0]const u8, c_int, *?*anyopaque, ?*?[*:0]const u8) c_int;
extern "c" fn sqlite3_step(?*anyopaque) c_int;
extern "c" fn sqlite3_column_blob(?*anyopaque, c_int) ?[*]const u8;
extern "c" fn sqlite3_column_bytes(?*anyopaque, c_int) c_int;
extern "c" fn sqlite3_finalize(?*anyopaque) c_int;

const Usage = struct { input_tokens: ?i64 = null, cache_read_input_tokens: ?i64 = null, cache_creation_input_tokens: ?i64 = null };
const QuotaBucket = struct { remaining_fraction: ?f64 = null, reset_in_seconds: ?i64 = null, disabled: ?bool = null };
const QuotaWindow = struct { h5: ?f64 = null, weekly: ?f64 = null, other: ?f64 = null };
const QuotaSummary = struct { gemini: QuotaWindow = .{}, argon: QuotaWindow = .{}, claude: QuotaWindow = .{} };
const ContextWindow = struct {
    total_input_tokens: ?i64 = null,
    context_window_size: ?i64 = null,
    current_usage: ?Usage = null,
};
const State = struct {
    terminal_width: ?usize = null,
    conversation_id: []const u8 = "",
    context_window: ContextWindow = .{},
    quota: ?std.json.ArrayHashMap(QuotaBucket) = null,
};

fn varint(data: []const u8, pos: *usize) ?u64 {
    var value: u64 = 0;
    var shift: u6 = 0;
    for (0..10) |_| {
        if (pos.* >= data.len) return null;
        const b = data[pos.*]; pos.* += 1;
        if (shift == 63 and b > 1) return null;
        value |= @as(u64, b & 0x7f) << shift;
        if (b & 0x80 == 0) return value;
        if (shift == 63) return null;
        shift += 7;
    }
    return null;
}
const Field = union(enum) { number: u64, bytes: []const u8 };
fn field(data: []const u8, wanted: u64) ?Field {
    var pos: usize = 0;
    var result: ?Field = null;
    while (pos < data.len) {
        const key = varint(data, &pos) orelse return null;
        if (key >> 3 == 0) return null;
        const f: Field = switch (key & 7) {
            0 => .{ .number = varint(data, &pos) orelse return null },
            2 => blk: {
                const size = varint(data, &pos) orelse return null;
                if (size > data.len - pos) return null;
                const end = pos + @as(usize, @intCast(size));
                const v = data[pos..end]; pos = end;
                break :blk .{ .bytes = v };
            },
            1, 5 => blk: {
                const size: usize = if (key & 7 == 1) 8 else 4;
                if (size > data.len - pos) return null;
                pos += size; break :blk .{ .number = 0 };
            },
            else => return null,
        };
        if (key >> 3 == wanted) result = f;
    }
    return result;
}
fn bytes(data: []const u8, id: u64) ?[]const u8 { const v = field(data, id) orelse return null; return if (v == .bytes) v.bytes else null; }
fn number(data: []const u8, id: u64) u64 { const v = field(data, id) orelse return 0; return if (v == .number) v.number else 0; }
const SpeedSample = struct { output: u64, seconds: f64 };
const SpeedAccumulator = struct {
    steady_output: f64 = 0,
    steady_seconds: f64 = 0,
    short_output: f64 = 0,
    short_seconds: f64 = 0,

    fn add(self: *SpeedAccumulator, sample: SpeedSample) void {
        if (sample.seconds >= 0.3) {
            self.steady_output += @floatFromInt(sample.output);
            self.steady_seconds += sample.seconds;
        } else {
            self.short_output += @floatFromInt(sample.output);
            self.short_seconds += sample.seconds;
        }
    }

    fn finish(self: SpeedAccumulator) ?f64 {
        if (self.steady_seconds >= 0.3 and self.steady_output > 0) {
            return self.steady_output / self.steady_seconds;
        }
        if (self.short_seconds >= 0.1 and self.short_output > 0) {
            return self.short_output / self.short_seconds;
        }
        return null;
    }
};
fn metadataSample(data: []const u8) ?SpeedSample {
    const chat = bytes(data, 1) orelse return null;
    const usage = bytes(chat, 4) orelse return null;
    const duration = bytes(chat, 12) orelse return null;
    const nanos = number(duration, 2);
    if (nanos >= 1_000_000_000) return null;
    const seconds = @as(f64, @floatFromInt(number(duration, 1))) + @as(f64, @floatFromInt(nanos)) / 1e9;
    const output = number(usage, 3);
    if (seconds < 0.1 or output == 0) return null;
    const speed = @as(f64, @floatFromInt(output)) / seconds;
    if (speed <= 0 or speed >= 1000) return null;
    return .{ .output = output, .seconds = seconds };
}
fn metadataSpeed(data: []const u8) ?f64 {
    const sample = metadataSample(data) orelse return null;
    return @as(f64, @floatFromInt(sample.output)) / sample.seconds;
}
fn fileUri(allocator: Allocator, path: []const u8, query: []const u8) ![:0]const u8 {
    var out = std.ArrayList(u8).init(allocator);
    try out.appendSlice(if (std.mem.startsWith(u8, path, "/")) "file://" else "file:///");
    for (path) |ch| {
        const byte: u8 = if (builtin.os.tag == .windows and ch == '\\') '/' else ch;
        switch (byte) {
            '%' => try out.appendSlice("%25"),
            '?' => try out.appendSlice("%3F"),
            '#' => try out.appendSlice("%23"),
            else => try out.append(byte),
        }
    }
    try out.append('?');
    try out.appendSlice(query);
    return out.toOwnedSliceSentinel(0);
}
fn isWalHeader(path: []const u8) bool {
    const file = std.fs.cwd().openFile(path, .{}) catch return false;
    defer file.close();
    var hdr: [20]u8 = undefined;
    const len = file.readAll(&hdr) catch return false;
    return len == hdr.len and (hdr[18] == 2 or hdr[19] == 2);
}
fn querySpeed(target: [:0]const u8, flags: c_int, err_out: *c_int, speed_out: *?f64) bool {
    speed_out.* = null;
    err_out.* = 0;
    var db: ?*anyopaque = null;
    if (sqlite3_open_v2(target, &db, flags, null) != 0) {
        if (db != null) {
            err_out.* = sqlite3_errcode(db);
            _ = sqlite3_close(db);
        }
        return false;
    }
    defer _ = sqlite3_close(db);
    var stmt: ?*anyopaque = null;
    if (sqlite3_prepare_v2(db, "SELECT data FROM gen_metadata WHERE data IS NOT NULL ORDER BY idx DESC LIMIT 12", -1, &stmt, null) != 0) {
        err_out.* = sqlite3_errcode(db);
        return false;
    }
    defer _ = sqlite3_finalize(stmt);
    var acc: SpeedAccumulator = .{};
    while (true) {
        const rc = sqlite3_step(stmt);
        if (rc == 101) break;
        if (rc != 100) {
            err_out.* = sqlite3_errcode(db);
            return false;
        }
        const ptr = sqlite3_column_blob(stmt, 0) orelse continue;
        const len = sqlite3_column_bytes(stmt, 0);
        if (len > 0) {
            if (metadataSample(ptr[0..@intCast(len)])) |sample| {
                acc.add(sample);
            }
        }
    }
    speed_out.* = acc.finish();
    return true;
}
fn lastSpeed(allocator: Allocator, id: []const u8) ?f64 {
    if (id.len != 36) return null;
    for (id) |ch| if (!std.ascii.isHex(ch) and ch != '-') { return null; };
    const home = common.home(allocator) catch return null;
    const db_name = std.fmt.allocPrint(allocator, "{s}.db", .{id}) catch return null;
    const path = common.join(allocator, &.{ home, ".gemini", "antigravity-cli", "conversations", db_name }) catch return null;
    const path_z = allocator.dupeZ(u8, path) catch return null;
    var err: c_int = 0;
    var speed: ?f64 = null;
    if (querySpeed(path_z, 1, &err, &speed)) return speed;
    // Closed WAL databases with no active -wal/-shm reject mode=ro because
    // SQLite cannot create -shm read-only; immutable=1 is safe when -wal is absent/empty.
    const primary = err & 0xff;
    if (primary == 5 or primary == 6 or !isWalHeader(path)) return null;
    const wal_path = std.fmt.allocPrint(allocator, "{s}-wal", .{path}) catch return null;
    if (std.fs.cwd().statFile(wal_path)) |st| {
        if (st.size > 0) return null;
    } else |_| {}
    const uri = fileUri(allocator, path, "immutable=1") catch return null;
    _ = querySpeed(uri, 0x41, &err, &speed);
    return speed;
}
// Transcript totals use logged input + cache reads + output, including completed
// CHECKPOINT requests. Cache writes are not exposed consistently in this log.
const TranscriptEntry = struct {
    type: []const u8 = "",
    status: []const u8 = "",
    input_tokens: std.json.Value = .null,
    cache_read_tokens: std.json.Value = .null,
    output_tokens: std.json.Value = .null,
};

fn loggedTokens(value: std.json.Value) ?i64 {
    return switch (value) {
        .integer => |n| if (n >= 0 and n <= 9_007_199_254_740_991) n else null,
        else => null,
    };
}
const SessionStats = struct {
    requests: usize = 0,
    recorded: usize = 0,
    input: i64 = 0,
    cached: i64 = 0,
    output: i64 = 0,
    compactions: usize = 0,

    fn ingest(self: *SessionStats, entry: TranscriptEntry) void {
        if (!std.mem.eql(u8, entry.status, "DONE")) return;
        const checkpoint = std.mem.eql(u8, entry.type, "CHECKPOINT");
        if (!checkpoint and !std.mem.eql(u8, entry.type, "PLANNER_RESPONSE")) return;
        if (checkpoint) self.compactions += 1;
        self.requests += 1;
        const input = loggedTokens(entry.input_tokens) orelse return;
        const cached = loggedTokens(entry.cache_read_tokens) orelse return;
        const output = loggedTokens(entry.output_tokens) orelse return;
        self.recorded += 1;
        self.input +|= input;
        self.cached +|= cached;
        self.output +|= output;
    }
};

const SessionCache = struct {
    version: u32 = 1,
    inode: std.fs.File.INode = 0,
    size: u64 = 0,
    mtime: i128 = 0,
    offset: u64 = 0,
    boundary_hash: u64 = 0,
    stats: SessionStats = .{},
};

fn transcriptBoundaryHash(file: std.fs.File, offset: u64) !u64 {
    // Sample both ends to catch truncate-and-regrow between refreshes.
    var sample: [256]u8 = undefined;
    const len: usize = @intCast(@min(offset, sample.len));
    if (try file.preadAll(sample[0..len], 0) != len) return error.EndOfStream;
    var hash = std.hash.Wyhash.init(0);
    hash.update(sample[0..len]);
    if (try file.preadAll(sample[0..len], offset - len) != len) return error.EndOfStream;
    hash.update(sample[0..len]);
    return hash.final();
}

fn appendSessionStats(reader: anytype, cache: *SessionCache) !void {
    var line = std.ArrayList(u8).init(std.heap.page_allocator);
    defer line.deinit();
    while (true) {
        // Leave an incomplete final line for the next refresh.
        reader.readUntilDelimiterArrayList(&line, '\n', 16 * 1024 * 1024) catch |err| {
            if (err == error.EndOfStream) return;
            return err;
        };
        cache.offset += line.items.len + 1;
        const parsed = std.json.parseFromSlice(TranscriptEntry, std.heap.page_allocator, line.items, .{ .ignore_unknown_fields = true }) catch continue;
        defer parsed.deinit();
        cache.stats.ingest(parsed.value);
    }
}

fn updateSessionStats(file: std.fs.File, previous: ?SessionCache) !SessionCache {
    const st = try file.stat();
    var cache: SessionCache = .{};
    if (previous) |old| {
        if (old.version == 1 and old.inode == st.inode and old.offset <= old.size and
            old.size <= st.size and (old.mtime == st.mtime or old.size < st.size) and
            old.boundary_hash == try transcriptBoundaryHash(file, old.offset)) cache = old;
    }
    if (cache.inode == st.inode and cache.size == st.size and cache.mtime == st.mtime) return cache;
    try file.seekTo(cache.offset);
    var limited = std.io.limitedReader(file.reader(), st.size - cache.offset);
    var buffered = std.io.bufferedReader(limited.reader());
    try appendSessionStats(buffered.reader(), &cache);
    cache.inode = st.inode;
    cache.size = st.size;
    cache.mtime = st.mtime;
    cache.boundary_hash = try transcriptBoundaryHash(file, cache.offset);
    return cache;
}

fn sessionStats(allocator: Allocator, id: []const u8) ?SessionStats {
    if (id.len != 36) return null;
    for (id) |ch| if (!std.ascii.isHex(ch) and ch != '-') { return null; };
    const home = common.home(allocator) catch return null;
    const path = common.join(allocator, &.{ home, ".gemini", "antigravity-cli", "brain", id, ".system_generated", "logs", "transcript.jsonl" }) catch return null;
    const file = std.fs.cwd().openFile(path, .{}) catch return null;
    defer file.close();
    const cache_name = std.fmt.allocPrint(allocator, "{s}.json", .{id}) catch return null;
    const cache_path = common.join(allocator, &.{ home, ".gemini", "agy-statusline", "sessions", cache_name }) catch return null;
    const raw = std.fs.cwd().readFileAlloc(allocator, cache_path, 4096) catch null;
    const previous = if (raw) |data| std.json.parseFromSlice(SessionCache, allocator, data, .{}) catch null else null;
    const cache = updateSessionStats(file, if (previous) |p| p.value else null) catch return null;
    if (previous == null or !std.meta.eql(previous.?.value, cache)) {
        // A failed cache write must not hide otherwise readable statistics.
        var out = std.ArrayList(u8).init(allocator);
        std.json.stringify(cache, .{}, out.writer()) catch return cache.stats;
        common.writeAtomic(cache_path, out.items) catch return cache.stats;
    }
    return cache.stats;
}

fn appendSessionMetrics(allocator: Allocator, metrics: []const u8, stats: ?SessionStats, width: usize) ![]const u8 {
    const reset = if (std.mem.endsWith(u8, metrics, "\x1b[0m\n")) "\x1b[0m\n" else "\n";
    const prefix = metrics[0 .. metrics.len - reset.len];
    const cp = if (stats) |s| try std.fmt.allocPrint(allocator, " | Compact: {d}", .{s.compactions}) else " | Compact: --";
    const compact = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{prefix, cp, reset});
    if (width > 0 and visibleLen(compact) > width) return metrics;
    const s = stats orelse return compact;
    if (s.recorded == 0) return compact;
    const total = s.input +| s.cached +| s.output;
    const coverage = if (s.recorded < s.requests) try std.fmt.allocPrint(allocator, " ({d}/{d})", .{s.recorded, s.requests}) else "";
    const input = @as(f64, @floatFromInt(s.input)) + @as(f64, @floatFromInt(s.cached));
    const cache = if (input > 0) try std.fmt.allocPrint(allocator, "{d:.1}%", .{100 * @as(f64, @floatFromInt(s.cached)) / input}) else "--";
    const full = try std.fmt.allocPrint(allocator, "{s}{s} | Log: {s} tok{s} | S.Cache: {s}{s}", .{prefix, cp, try formatTokens(allocator, total), coverage, cache, reset});
    return if (width > 0 and visibleLen(full) <= width) full else compact;
}

fn formatTokens(allocator: Allocator, value: i64) ![]const u8 {
    const n = if (value >= 1000) @divTrunc(value, 1000) else value;
    const raw = try std.fmt.allocPrint(allocator, "{d}", .{n});
    var out = std.ArrayList(u8).init(allocator);
    for (raw, 0..) |ch, i| {
        if (i > 0 and (raw.len - i) % 3 == 0) try out.append(',');
        try out.append(ch);
    }
    if (value >= 1000) try out.append('K');
    return out.toOwnedSlice();
}
fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn updateMin(slot: *?f64, val: f64) void {
    slot.* = if (slot.*) |cur| @min(cur, val) else val;
}

fn recordWindow(w: *QuotaWindow, key: []const u8, val: f64) void {
    if (containsIgnoreCase(key, "5h")) {
        updateMin(&w.h5, val);
    } else if (containsIgnoreCase(key, "weekly")) {
        updateMin(&w.weekly, val);
    } else {
        updateMin(&w.other, val);
    }
}

fn summarizeQuota(quota: ?std.json.ArrayHashMap(QuotaBucket)) QuotaSummary {
    var summary: QuotaSummary = .{};
    const q = quota orelse return summary;
    var it = q.map.iterator();
    while (it.next()) |entry| {
        const frac = entry.value_ptr.remaining_fraction orelse continue;
        const clamped = @max(0.0, @min(1.0, frac));
        const key = entry.key_ptr.*;
        if (containsIgnoreCase(key, "argon")) {
            recordWindow(&summary.argon, key, clamped);
        } else if (containsIgnoreCase(key, "gemini") or containsIgnoreCase(key, "hydrogen") or containsIgnoreCase(key, "flash")) {
            recordWindow(&summary.gemini, key, clamped);
        } else if (containsIgnoreCase(key, "3p") or containsIgnoreCase(key, "claude") or containsIgnoreCase(key, "gpt") or containsIgnoreCase(key, "anthropic")) {
            recordWindow(&summary.claude, key, clamped);
        }
    }
    return summary;
}

fn visibleLen(s: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\x1b' and i + 1 < s.len and s[i + 1] == '[') {
            i += 2;
            while (i < s.len and s[i] != 'm') : (i += 1) {}
            if (i < s.len) i += 1;
            continue;
        }
        if (s[i] != '\n' and (s[i] & 0xC0) != 0x80) count += 1;
        i += 1;
    }
    return count;
}

const QuotaChip = struct {
    color: []const u8,
    text: []const u8,
};

fn formatQuotaText(allocator: Allocator, label: []const u8, w: QuotaWindow, separator: []const u8) !?[]const u8 {
    if (w.h5 != null and w.weekly != null) {
        return try std.fmt.allocPrint(allocator, "{s} {d:.0}%{s}{d:.0}%", .{ label, w.h5.? * 100.0, separator, w.weekly.? * 100.0 });
    }
    if (w.h5 orelse w.weekly orelse w.other) |v| {
        return try std.fmt.allocPrint(allocator, "{s} {d:.0}%", .{ label, v * 100.0 });
    }
    return null;
}

fn collectQuotaChips(allocator: Allocator, quota: QuotaSummary, palette: CliPalette, buf: *[3]QuotaChip, width: usize) ![]const QuotaChip {
    var len: usize = 0;
    // The middle dot can occupy two columns in East Asian terminal settings.
    const separator = if (width == 0) " · " else " / ";
    const entries = .{
        .{ palette.gemini, "Gemini", quota.gemini },
        .{ palette.argon, "Argon", quota.argon },
        .{ palette.claude, "Claude", quota.claude },
    };
    inline for (entries) |entry| {
        if (try formatQuotaText(allocator, entry[1], entry[2], separator)) |text| {
            buf[len] = .{ .color = if (palette.use_ansi) entry[0] else "", .text = text };
            len += 1;
        }
    }
    return buf[0..len];
}

fn renderContext(allocator: Allocator, cw: ContextWindow) ![]const u8 {
    const total = cw.context_window_size orelse return "Ctx: --";
    if (total <= 0) return "Ctx: --";
    var used: ?i64 = null;
    if (cw.current_usage) |u| {
        if (u.input_tokens != null and u.cache_read_input_tokens != null and u.cache_creation_input_tokens != null) {
            const in_t = u.input_tokens.?;
            const read_t = u.cache_read_input_tokens.?;
            const create_t = u.cache_creation_input_tokens.?;
            if (in_t >= 0 and read_t >= 0 and create_t >= 0) {
                used = in_t +| read_t +| create_t;
            }
        }
    }
    if (used == null) {
        if (cw.total_input_tokens) |t| {
            if (t >= 0) used = t;
        }
    }
    const u_val = used orelse return "Ctx: --";
    return std.fmt.allocPrint(allocator, "Ctx: {s}/{s}", .{ try formatTokens(allocator, u_val), try formatTokens(allocator, total) });
}

fn renderMetrics(allocator: Allocator, cw: ContextWindow, speed: ?f64, color: []const u8, width: usize) ![]const u8 {
    const speed_number = if (speed) |s| try std.fmt.allocPrint(allocator, "{d:.0}", .{s}) else "--";
    const speed_unit = if (speed != null) " token/s" else "";
    const ctx_text = try renderContext(allocator, cw);
    const end = if (color.len > 0) "\x1b[0m\n" else "\n";
    var cache_hit: []const u8 = "--";
    var cache_read: []const u8 = "";
    if (cw.current_usage) |usage| {
        const input = usage.input_tokens orelse -1;
        const read = usage.cache_read_input_tokens orelse -1;
        const create = usage.cache_creation_input_tokens orelse -1;
        const total = @as(f64, @floatFromInt(input)) + @as(f64, @floatFromInt(read));
        if (input >= 0 and read >= 0 and create >= 0 and (create == 0 or read > 0) and total > 0) {
            cache_hit = try std.fmt.allocPrint(allocator, "{d:.1}%", .{100 * @as(f64, @floatFromInt(read)) / total});
            cache_read = try std.fmt.allocPrint(allocator, " | Cache read: {s}", .{try formatTokens(allocator, read)});
        }
    }
    const full = try std.fmt.allocPrint(allocator, "{s}Cache hit: {s}{s} | {s} | Last avg speed: {s}{s}{s}", .{
        color, cache_hit, cache_read, ctx_text, speed_number, speed_unit, end,
    });
    if (width == 0 or visibleLen(full) <= width) return full;

    const short_speed = if (speed != null) try std.fmt.allocPrint(allocator, "{s} tok/s", .{speed_number}) else "Speed: --";
    const short_cache = try std.fmt.allocPrint(allocator, "Cache: {s}", .{cache_hit});
    var compact = std.ArrayList(u8).init(allocator);
    try compact.appendSlice(color);
    var used: usize = 0;
    for ([_][]const u8{ ctx_text, short_speed, short_cache }) |metric| {
        const sep = if (used == 0) "" else " | ";
        if (used + sep.len + metric.len > width) continue;
        try compact.appendSlice(sep);
        try compact.appendSlice(metric);
        used += sep.len + metric.len;
    }
    if (used == 0) try compact.append('-');
    try compact.appendSlice(end);
    return compact.toOwnedSlice();
}

// Persist the last quota snapshot so other surfaces (the Desktop sidebar panel)
// can render absolute reset times instead of the relative "resets in 2d 4h"
// wording. Purely local, read-only with respect to AGY state.
const QuotaCacheBucket = struct { key: []const u8, remaining_fraction: f64, reset_at: ?i64 = null };
const QuotaCache = struct {
    schema: u32 = 1,
    source: []const u8 = "agy-statusline",
    observed_at: i64,
    buckets: []const QuotaCacheBucket,
};

fn quotaCachePath(allocator: Allocator) ?[]const u8 {
    if (std.process.getEnvVarOwned(allocator, "AGY_STATUSLINE_QUOTA_FILE")) |path| {
        if (path.len > 0) return path;
    } else |_| {}
    const home = common.home(allocator) catch return null;
    if (home.len == 0) return null;
    return common.join(allocator, &.{ home, ".gemini", "agy-statusline", "quota.json" }) catch null;
}

fn writeQuotaSnapshot(allocator: Allocator, quota: ?std.json.ArrayHashMap(QuotaBucket)) void {
    const quota_map = quota orelse return;
    const now = std.time.timestamp();
    var buckets = std.ArrayList(QuotaCacheBucket).init(allocator);
    var it = quota_map.map.iterator();
    while (it.next()) |entry| {
        const frac = entry.value_ptr.remaining_fraction orelse continue;
        if (std.math.isNan(frac)) continue;
        var reset_at: ?i64 = null;
        if (entry.value_ptr.reset_in_seconds) |seconds| {
            // Guard against absurd values so a corrupt payload cannot move a reset
            // window years into the future.
            if (seconds > 0 and seconds < 400 * 24 * 3600) reset_at = now + seconds;
        }
        buckets.append(.{
            .key = entry.key_ptr.*,
            .remaining_fraction = @max(0.0, @min(1.0, frac)),
            .reset_at = reset_at,
        }) catch return;
    }
    if (buckets.items.len == 0) return;

    var out = std.ArrayList(u8).init(allocator);
    std.json.stringify(QuotaCache{ .observed_at = now, .buckets = buckets.items }, .{ .emit_null_optional_fields = false }, out.writer()) catch return;

    const path = quotaCachePath(allocator) orelse return;
    common.writeAtomic(path, out.items) catch return;
}

const CliPalette = struct {
    base: []const u8,
    low_speed: []const u8,
    gemini: []const u8,
    argon: []const u8,
    claude: []const u8,
    fill_background: bool = true,
    use_ansi: bool = true,

    const dark: CliPalette = .{
        .base = "\x1b[48;5;25;38;5;231m",
        .low_speed = "\x1b[48;5;178;38;5;16m",
        .gemini = "\x1b[48;5;38;38;5;16m",
        .argon = "\x1b[48;5;80;38;5;16m",
        .claude = "\x1b[48;5;208;38;5;16m",
    };
    const light: CliPalette = .{
        .base = "\x1b[48;5;254;38;5;238m",
        .low_speed = "\x1b[48;5;223;38;5;94m",
        .gemini = "\x1b[48;5;153;38;5;24m",
        .argon = "\x1b[48;5;194;38;5;22m",
        .claude = "\x1b[48;5;216;38;5;52m",
    };
    const plain: CliPalette = .{
        .base = "",
        .low_speed = "\x1b[1m",
        .gemini = "",
        .argon = "",
        .claude = "",
        .fill_background = false,
    };
    const ansi: CliPalette = .{
        .base = "",
        .low_speed = "\x1b[1m",
        .gemini = "\x1b[34m",
        .argon = "\x1b[36m",
        .claude = "\x1b[33m",
        .fill_background = false,
    };
    const no_color: CliPalette = .{
        .base = "",
        .low_speed = "",
        .gemini = "",
        .argon = "",
        .claude = "",
        .fill_background = false,
        .use_ansi = false,
    };

    fn metricsColor(self: CliPalette, speed: ?f64) []const u8 {
        return if (speed != null and speed.? < 50) self.low_speed else self.base;
    }
};

fn cubeChannel(v: u8) u32 {
    return if (v == 0) 0 else 55 + @as(u32, v) * 40;
}

fn isLightAnsiIndex(bg: u8) bool {
    const xterm_colors = [_]u24{
        0x000000, 0xcd0000, 0x00cd00, 0xcdcd00, 0x0000ee, 0xcd00cd, 0x00cdcd, 0xe5e5e5,
        0x7f7f7f, 0xff0000, 0x00ff00, 0xffff00, 0x5c5cff, 0xff00ff, 0x00ffff, 0xffffff,
    };
    if (bg < xterm_colors.len) {
        const rgb: u32 = xterm_colors[bg];
        return isLightRgb(rgb >> 16, (rgb >> 8) & 0xff, rgb & 0xff);
    }
    if (bg >= 232) return bg >= 250;
    const idx = bg - 16;
    const r = cubeChannel(idx / 36);
    const g = cubeChannel((idx % 36) / 6);
    const b = cubeChannel(idx % 6);
    return isLightRgb(r, g, b);
}

fn isLightRgb(r: u32, g: u32, b: u32) bool {
    return 2126 * r + 7152 * g + 722 * b >= 1_800_000;
}

fn detectLightTerminal(colorfgbg: ?[]const u8) bool {
    const raw = colorfgbg orelse return false;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const sep = std.mem.lastIndexOfScalar(u8, trimmed, ';') orelse return false;
    const bg_text = std.mem.trim(u8, trimmed[sep + 1 ..], " \t\r\n");
    const bg = std.fmt.parseInt(u8, bg_text, 10) catch return false;
    return isLightAnsiIndex(bg);
}

fn resolveCliPalette(theme_raw: []const u8, colorfgbg: ?[]const u8, no_color_env: ?[]const u8) CliPalette {
    const theme = std.mem.trim(u8, theme_raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(theme, "light")) return CliPalette.light;
    if (std.ascii.eqlIgnoreCase(theme, "dark")) return CliPalette.dark;
    if (std.ascii.eqlIgnoreCase(theme, "plain")) return CliPalette.plain;
    if (std.ascii.eqlIgnoreCase(theme, "ansi")) return CliPalette.ansi;
    if (no_color_env) |v| {
        if (v.len > 0) return CliPalette.no_color;
    }
    return if (detectLightTerminal(colorfgbg)) CliPalette.light else CliPalette.dark;
}

fn settingsPath(allocator: Allocator) ?[]const u8 {
    if (common.env(allocator, "AGY_STATUSLINE_SETTINGS")) |path| {
        if (path.len > 0) return path;
    }
    return settings.defaultPath(allocator) catch null;
}

fn readRegularJson(allocator: Allocator, path: []const u8) common.V {
    const cwd = std.fs.cwd();
    const file: std.fs.File = if (builtin.os.tag == .windows)
        cwd.openFile(path, .{}) catch return .null
    else
        .{ .handle = std.posix.openat(cwd.fd, path, .{ .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0) catch return .null };
    defer file.close();
    const st = file.stat() catch return .null;
    if (st.kind != .file) return .null;
    const raw = file.readToEndAlloc(allocator, 2 * 1024 * 1024) catch return .null;
    return common.parse(allocator, raw) catch .null;
}

fn loadCliPalette(allocator: Allocator) CliPalette {
    const no_color_env = common.env(allocator, "NO_COLOR");
    const colorfgbg = common.env(allocator, "COLORFGBG");
    const path = settingsPath(allocator) orelse return resolveCliPalette("", colorfgbg, no_color_env);
    const config = readRegularJson(allocator, path);
    const theme = common.str(common.get(common.get(config, "cli"), "theme"));
    return resolveCliPalette(theme, colorfgbg, no_color_env);
}

fn quotaRowWidth(chips: []const QuotaChip, fill_background: bool, pad_first: bool, sep_len: usize) usize {
    var total: usize = 0;
    for (chips, 0..) |chip, i| {
        const text_len = visibleLen(chip.text);
        if (fill_background) {
            const left_pad: usize = if (pad_first or i > 0) 1 else 0;
            total += left_pad + text_len + 1;
        } else {
            if (i > 0) total += sep_len;
            total += text_len;
        }
    }
    return total;
}

fn appendQuotaChips(out: *std.ArrayList(u8), chips: []const QuotaChip, palette: CliPalette, base_color: []const u8, pad_first: bool, sep: []const u8) !void {
    var any_ansi = false;
    for (chips, 0..) |chip, i| {
        if (palette.fill_background) {
            const left_pad = if (pad_first or i > 0) " " else "";
            try out.appendSlice(chip.color);
            try out.appendSlice(left_pad);
            try out.appendSlice(chip.text);
            try out.append(' ');
            if (chip.color.len > 0) any_ansi = true;
        } else {
            if (i > 0) {
                if (any_ansi) try out.appendSlice("\x1b[0m");
                try out.appendSlice(sep);
                any_ansi = false;
            }
            if (chip.color.len > 0) {
                try out.appendSlice(chip.color);
                any_ansi = true;
            }
            try out.appendSlice(chip.text);
        }
    }
    if (palette.fill_background and palette.use_ansi) {
        try out.appendSlice(base_color);
        any_ansi = true;
    }
    if (any_ansi) try out.appendSlice("\x1b[0m");
}

fn appendLineWithPadding(out: *std.ArrayList(u8), line: []const u8, width: usize, fill_background: bool) !void {
    if (!fill_background) {
        try out.appendSlice(line);
        return;
    }
    const padding = width -| visibleLen(line);
    const suffix = if (std.mem.endsWith(u8, line, "\x1b[0m\n")) "\x1b[0m\n" else "\n";
    try out.appendSlice(line[0 .. line.len - suffix.len]);
    try out.appendNTimes(' ', padding);
    try out.appendSlice(suffix);
}

fn appendWrappedQuotaRows(out: *std.ArrayList(u8), chips: []const QuotaChip, palette: CliPalette, base_color: []const u8, width: usize) !void {
    if (chips.len == 0) return;
    const row_sep: []const u8 = if (!palette.fill_background and width > 0 and
        quotaRowWidth(chips, false, false, 3) > width and
        quotaRowWidth(chips, false, false, 1) <= width) " " else " | ";
    var start: usize = 0;
    while (start < chips.len) {
        const first = chips[start];
        const first_padding: usize = @intFromBool(palette.fill_background);
        if (width > 0 and first.text.len + first_padding > width) {
            try out.appendSlice(first.color);
            // Quota text is ASCII whenever the terminal width is known.
            if (first.text.len > width) {
                try out.appendSlice(first.text[0 .. width - 1]);
                try out.append('~');
            } else {
                try out.appendSlice(first.text);
            }
            if (first.color.len > 0) try out.appendSlice("\x1b[0m");
            try out.append('\n');
            start += 1;
            continue;
        }
        var end: usize = start + 1;
        var sep: []const u8 = row_sep;
        if (width == 0) {
            end = chips.len;
        } else {
            while (end < chips.len) : (end += 1) {
                const slice = chips[start .. end + 1];
                if (quotaRowWidth(slice, palette.fill_background, false, sep.len) <= width) continue;
                if (!palette.fill_background and sep.len > 1 and
                    quotaRowWidth(slice, false, false, 1) <= width)
                {
                    sep = " ";
                    continue;
                }
                break;
            }
        }
        const row_start = out.items.len;
        try appendQuotaChips(out, chips[start..end], palette, base_color, false, sep);
        if (palette.fill_background) {
            const padding = width -| visibleLen(out.items[row_start..]);
            if (padding > 0 and std.mem.endsWith(u8, out.items[row_start..], "\x1b[0m")) {
                out.items.len -= "\x1b[0m".len;
                try out.appendNTimes(' ', padding);
                try out.appendSlice("\x1b[0m");
            }
        }
        try out.append('\n');
        start = end;
    }
}

fn render(allocator: Allocator, cw: ContextWindow, speed: ?f64, quota: QuotaSummary) ![]const u8 {
    const palette = CliPalette.dark;
    const color = palette.metricsColor(speed);
    const metrics = try renderMetrics(allocator, cw, speed, color, 0);
    var out = std.ArrayList(u8).init(allocator);
    try writeStatusLine(allocator, out.writer(), metrics, quota, palette, color, 0);
    return out.toOwnedSlice();
}

fn writeStatusLine(allocator: Allocator, writer: anytype, metrics: []const u8, quota: QuotaSummary, palette: CliPalette, color: []const u8, width: usize) !void {
    var out = std.ArrayList(u8).init(allocator);
    var chip_buf: [3]QuotaChip = undefined;
    const chips = try collectQuotaChips(allocator, quota, palette, &chip_buf, width);
    if (chips.len == 0) {
        try appendLineWithPadding(&out, metrics, width, palette.fill_background);
        return writer.writeAll(out.items);
    }
    const single_width = visibleLen(metrics) + 3 + quotaRowWidth(chips, palette.fill_background, true, 3);
    if (width == 0 or single_width <= width) {
        const has_reset = std.mem.endsWith(u8, metrics, "\x1b[0m\n");
        const suffix_len = if (has_reset) "\x1b[0m\n".len else "\n".len;
        const row_start = out.items.len;
        try out.appendSlice(metrics[0 .. metrics.len - suffix_len]);
        if (has_reset and !palette.fill_background) try out.appendSlice("\x1b[0m");
        try out.appendSlice(" | ");
        try appendQuotaChips(&out, chips, palette, color, true, " | ");
        if (palette.fill_background) {
            const padding = width -| visibleLen(out.items[row_start..]);
            if (padding > 0 and std.mem.endsWith(u8, out.items[row_start..], "\x1b[0m")) {
                out.items.len -= "\x1b[0m".len;
                try out.appendNTimes(' ', padding);
                try out.appendSlice("\x1b[0m");
            }
        }
        try out.append('\n');
        return writer.writeAll(out.items);
    }
    try appendLineWithPadding(&out, metrics, width, palette.fill_background);
    try appendWrappedQuotaRows(&out, chips, palette, color, width);
    try writer.writeAll(out.items);
}

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator); defer arena.deinit();
    const a = arena.allocator();
    // Present so installers and `--doctor` can probe that the binary executes at
    // all (a Gatekeeper denial shows up as SIGKILL before any stdout).
    for (try std.process.argsAlloc(a)) |arg| {
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            try std.io.getStdOut().writeAll("agy-statusline " ++ version ++ "\n");
            return;
        }
    }
    const input = std.io.getStdIn().reader().readAllAlloc(a, 1024 * 1024) catch "";
    const state = std.json.parseFromSlice(State, a, input, .{ .ignore_unknown_fields = true }) catch null;
    if (state) |s| startCliNotch(a, s.value.conversation_id);
    const cw = if (state) |s| s.value.context_window else ContextWindow{};
    const speed = if (state) |s| lastSpeed(a, s.value.conversation_id) else null;
    const quota = if (state) |s| summarizeQuota(s.value.quota) else QuotaSummary{};
    writeQuotaSnapshot(a, if (state) |s| s.value.quota else null);
    const width = if (state) |s| @min(s.value.terminal_width orelse 0, 1000) else 0;
    const palette = loadCliPalette(a);
    const color = palette.metricsColor(speed);
    const metrics = try appendSessionMetrics(a, try renderMetrics(a, cw, speed, color, width), if (state) |s| sessionStats(a, s.value.conversation_id) else null, width);
    try writeStatusLine(a, std.io.getStdOut().writer(), metrics, quota, palette, color, width);
}

fn startCliNotch(a: Allocator, id: []const u8) void {
    if (comptime builtin.os.tag != .macos) return;
    if (!common.validId(id) or common.env(a, "AGY_NO_NOTCH") != null) return;
    const exe = std.fs.selfExePathAlloc(a) catch return;
    const root = common.env(a, "AGY_CLI_DIR") orelse (std.fs.path.dirname(exe) orelse return);
    const backend = common.join(a, &.{ root, "sidecars", "status", "agy-desktop-backend" }) catch return;
    std.fs.cwd().access(backend, .{}) catch return;
    var child = std.process.Child.init(&.{ backend, "cli-status", "--desktop-root", root, "--conversation-id", id }, a);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    // The short-lived statusline must never wait for menu bar startup.
    _ = child.spawn() catch {};
}

test "formatting and speed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    const text = try formatTokens(a, 1_234_567); defer a.free(text);
    try std.testing.expectEqualStrings("1,234K", text);
    const data = [_]u8{0x0a,0x08,0x22,0x02,0x18,0x64,0x62,0x02,0x08,0x02};
    try std.testing.expectEqual(@as(?f64, 50), metadataSpeed(&data));
    // Unrealistic burst (>=1000 tok/s) is filtered out.
    const burst = [_]u8{0x0a,0x0d,0x22,0x03,0x18,0xe8,0x07,0x62,0x06,0x08,0x00,0x10,0x80,0x94,0xeb,0xdc,0x03};
    // output=1000, seconds=0.5 (500_000_000 ns) -> 2000 tok/s -> null
    try std.testing.expectEqual(@as(?f64, null), metadataSpeed(&burst));
    // Prefer steady (>=0.3s) samples over short (0.1s..0.3s) burst samples, falling back only when no steady sample exists.
    var acc_steady: SpeedAccumulator = .{};
    acc_steady.add(.{ .output = 160, .seconds = 0.2 }); // 800 tok/s short burst
    acc_steady.add(.{ .output = 200, .seconds = 1.0 }); // 200 tok/s steady
    try std.testing.expectApproxEqAbs(@as(f64, 200), acc_steady.finish().?, 1e-6);
    var acc_short: SpeedAccumulator = .{};
    acc_short.add(.{ .output = 100, .seconds = 0.2 }); // 500 tok/s short fallback
    try std.testing.expectApproxEqAbs(@as(f64, 500), acc_short.finish().?, 1e-6);
    try std.testing.expectEqual(@as(?f64, null), (SpeedAccumulator{}).finish());
    try std.testing.expectEqual(@as(?f64, null), metadataSpeed(&.{0x0a,0xff}));
    const line = try render(a, .{ .context_window_size = 1_048_576, .current_usage = .{ .input_tokens = 200, .cache_read_input_tokens = 800, .cache_creation_input_tokens = 0 } }, 12.6, .{}); defer a.free(line);
    try std.testing.expectEqualStrings("\x1b[48;5;178;38;5;16mCache hit: 80.0% | Cache read: 800 | Ctx: 1K/1,048K | Last avg speed: 13 token/s\x1b[0m\n", line);
    const write_with_read = try render(a, .{ .context_window_size = 1_048_576, .current_usage = .{ .input_tokens = 200, .cache_read_input_tokens = 800, .cache_creation_input_tokens = 500 } }, 12.6, .{}); defer a.free(write_with_read);
    try std.testing.expectEqualStrings("\x1b[48;5;178;38;5;16mCache hit: 80.0% | Cache read: 800 | Ctx: 1K/1,048K | Last avg speed: 13 token/s\x1b[0m\n", write_with_read);
    const write_only = try render(a, .{ .context_window_size = 1_048_576, .current_usage = .{ .input_tokens = 200, .cache_read_input_tokens = 0, .cache_creation_input_tokens = 500 } }, 12.6, .{}); defer a.free(write_only);
    try std.testing.expectEqualStrings("\x1b[48;5;178;38;5;16mCache hit: -- | Ctx: 700/1,048K | Last avg speed: 13 token/s\x1b[0m\n", write_only);
}

test "quota summary and rendering" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    const json =
        \\{"terminal_width":110,"quota":{"gemini-weekly":{"remaining_fraction":0.9875},"gemini-5h":{"remaining_fraction":0.9815},"gemini-argon-wtu-weekly":{"remaining_fraction":1},"3p-5h":{"remaining_fraction":1},"3p-weekly":{"remaining_fraction":0.85}}}
    ;
    const state = try std.json.parseFromSlice(State, a, json, .{ .ignore_unknown_fields = true });
    const quota = summarizeQuota(state.value.quota);
    try std.testing.expectApproxEqAbs(@as(f64, 0.9815), quota.gemini.h5.?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0.9875), quota.gemini.weekly.?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), quota.argon.weekly.?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), quota.claude.h5.?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0.85), quota.claude.weekly.?, 1e-6);
    const line = try render(a, .{}, 60, quota);
    try std.testing.expectEqualStrings("\x1b[48;5;25;38;5;231mCache hit: -- | Ctx: -- | Last avg speed: 60 token/s | \x1b[48;5;38;38;5;16m Gemini 98% · 99% \x1b[48;5;80;38;5;16m Argon 100% \x1b[48;5;208;38;5;16m Claude 100% · 85% \x1b[48;5;25;38;5;231m\x1b[0m\n", line);
    try std.testing.expectEqual(@as(usize, 104), visibleLen(line));
}

test "wrapped quota starts at the left edge with the light palette" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const palette = CliPalette.light;
    const color = palette.metricsColor(49);
    const metrics = try renderMetrics(a, .{}, 49, color, 0);
    const quota: QuotaSummary = .{ .argon = .{ .weekly = 1 }, .claude = .{ .h5 = 0.85 } };
    const width = visibleLen(metrics);
    var out = std.ArrayList(u8).init(a);
    try writeStatusLine(a, out.writer(), metrics, quota, palette, color, width);
    var lines = std.mem.splitScalar(u8, out.items, '\n');
    const first = lines.next().?;
    const second = lines.next().?;
    try std.testing.expectEqualStrings(metrics[0 .. metrics.len - 1], first);
    try std.testing.expect(std.mem.startsWith(u8, second, "\x1b[48;5;194;38;5;22mArgon 100% \x1b[48;5;216;38;5;52m Claude 85% "));
    try std.testing.expect(std.mem.endsWith(u8, second, "\x1b[0m"));
    try std.testing.expectEqualStrings("\x1b[48;5;223;38;5;94m", color);
    try std.testing.expectEqualStrings("\x1b[48;5;254;38;5;238m", palette.metricsColor(50));
    try std.testing.expectEqual(width, visibleLen(second));
}

test "cli theme resolution supports auto, plain, ansi, and NO_COLOR" {
    // Explicit cli.theme overrides global NO_COLOR per no-color.org.
    try std.testing.expectEqualDeep(CliPalette.light, resolveCliPalette("light", "15;0", "1"));
    try std.testing.expectEqualDeep(CliPalette.plain, resolveCliPalette(" PLAIN ", "0;15", "1"));
    try std.testing.expectEqualDeep(CliPalette.ansi, resolveCliPalette(" ANSI ", "0;15", "1"));
    try std.testing.expectEqualDeep(CliPalette.dark, resolveCliPalette("DARK", "0;15", "1"));
    try std.testing.expectEqualDeep(CliPalette.no_color, resolveCliPalette("auto", "0;15", "1"));
    try std.testing.expectEqualDeep(CliPalette.no_color, resolveCliPalette("", "15;0", "1"));
    try std.testing.expectEqualDeep(CliPalette.light, resolveCliPalette("auto", "0;15", ""));
    try std.testing.expectEqualDeep(CliPalette.light, resolveCliPalette("", "0;default;7", null));
    try std.testing.expectEqualDeep(CliPalette.light, resolveCliPalette("auto", "0;255", null));
    try std.testing.expectEqualDeep(CliPalette.light, resolveCliPalette("auto", "0;231", null));
    for ([_][]const u8{ "0;11", "0;226", "0;14", "0;51" }) |colorfgbg| {
        try std.testing.expectEqualDeep(CliPalette.light, resolveCliPalette("auto", colorfgbg, null));
    }
    try std.testing.expectEqualDeep(CliPalette.dark, resolveCliPalette("auto", "15;12", null));
    try std.testing.expectEqualDeep(CliPalette.dark, resolveCliPalette("auto", "15;0", null));
    try std.testing.expectEqualDeep(CliPalette.dark, resolveCliPalette("auto", "15;8", null));
    try std.testing.expectEqualDeep(CliPalette.dark, resolveCliPalette("auto", "15;232", null));
    try std.testing.expectEqualDeep(CliPalette.dark, resolveCliPalette("auto", null, null));
}

test "plain and NO_COLOR wrap cleanly within narrow widths without ANSI leaks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full_quota: QuotaSummary = .{
        .gemini = .{ .h5 = 1, .weekly = 1 },
        .argon = .{ .h5 = 1, .weekly = 1 },
        .claude = .{ .h5 = 1, .weekly = 1 },
    };

    const plain_color = CliPalette.plain.metricsColor(49);
    const plain_metrics = try renderMetrics(a, .{}, 49, plain_color, 120);
    var plain_wide = std.ArrayList(u8).init(a);
    try writeStatusLine(a, plain_wide.writer(), plain_metrics, .{ .argon = .{ .weekly = 1 }, .claude = .{ .h5 = 0.85 } }, CliPalette.plain, plain_color, 120);
    try std.testing.expectEqualStrings("\x1b[1mCache hit: -- | Ctx: -- | Last avg speed: 49 token/s\x1b[0m | Argon 100% | Claude 85%\n", plain_wide.items);

    // At 58 columns, 3 full quota groups switch from " | " (59 cols) to " " (55 cols) and stay within width.
    var plain_58 = std.ArrayList(u8).init(a);
    try writeStatusLine(a, plain_58.writer(), plain_metrics, full_quota, CliPalette.plain, plain_color, 58);
    var p58_lines = std.mem.splitScalar(u8, plain_58.items, '\n');
    _ = p58_lines.next().?;
    const p58_quota = p58_lines.next().?;
    try std.testing.expectEqualStrings("Gemini 100% / 100% Argon 100% / 100% Claude 100% / 100%", p58_quota);
    try std.testing.expect(visibleLen(p58_quota) <= 58);

    // At 40 columns, NO_COLOR splits across chip boundaries with zero ANSI escape sequences.
    const nc_color = CliPalette.no_color.metricsColor(49);
    const nc_metrics = try renderMetrics(a, .{}, 49, nc_color, 40);
    var nc_40 = std.ArrayList(u8).init(a);
    try writeStatusLine(a, nc_40.writer(), nc_metrics, full_quota, CliPalette.no_color, nc_color, 40);
    try std.testing.expect(std.mem.indexOfScalar(u8, nc_40.items, '\x1b') == null);
    try std.testing.expectEqualStrings("Ctx: -- | 49 tok/s | Cache: --\nGemini 100% / 100% | Argon 100% / 100%\nClaude 100% / 100%\n", nc_40.items);
}

test "ansi theme colors quota chips with foreground ANSI codes and no background fill" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full_quota: QuotaSummary = .{
        .gemini = .{ .h5 = 1, .weekly = 1 },
        .argon = .{ .h5 = 1, .weekly = 1 },
        .claude = .{ .h5 = 1, .weekly = 1 },
    };

    const normal_color = CliPalette.ansi.metricsColor(60);
    const normal_metrics = try renderMetrics(a, .{}, 60, normal_color, 140);
    var ansi_wide = std.ArrayList(u8).init(a);
    try writeStatusLine(a, ansi_wide.writer(), normal_metrics, .{ .gemini = .{ .h5 = 0.98 }, .argon = .{ .weekly = 1 }, .claude = .{ .h5 = 0.85 } }, CliPalette.ansi, normal_color, 140);
    try std.testing.expectEqualStrings(
        "Cache hit: -- | Ctx: -- | Last avg speed: 60 token/s | \x1b[34mGemini 98%\x1b[0m | \x1b[36mArgon 100%\x1b[0m | \x1b[33mClaude 85%\x1b[0m\n",
        ansi_wide.items,
    );

    // At 58 columns, 3 full quota groups switch separator from " | " to " " while keeping resets clean.
    const low_color = CliPalette.ansi.metricsColor(49);
    const low_metrics = try renderMetrics(a, .{}, 49, low_color, 58);
    var ansi_58 = std.ArrayList(u8).init(a);
    try writeStatusLine(a, ansi_58.writer(), low_metrics, full_quota, CliPalette.ansi, low_color, 58);
    var a58_lines = std.mem.splitScalar(u8, ansi_58.items, '\n');
    const a58_first = a58_lines.next().?;
    const a58_quota = a58_lines.next().?;
    try std.testing.expectEqualStrings("\x1b[1mCache hit: -- | Ctx: -- | Last avg speed: 49 token/s\x1b[0m", a58_first);
    try std.testing.expectEqualStrings(
        "\x1b[34mGemini 100% / 100%\x1b[0m \x1b[36mArgon 100% / 100%\x1b[0m \x1b[33mClaude 100% / 100%\x1b[0m",
        a58_quota,
    );
    try std.testing.expect(visibleLen(a58_quota) <= 58);
}

test "transcript totals and width-aware session metrics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    const log =
        \\{"type":"PLANNER_RESPONSE","status":"DONE","input_tokens":100,"cache_read_tokens":900,"output_tokens":100}
        \\{"type":"PLANNER_RESPONSE","status":"DONE","input_tokens":900,"cache_read_tokens":100,"output_tokens":100}
        \\{"type":"CHECKPOINT","status":"DONE"}
        \\{"type":"PLANNER_RESPONSE","status":"GENERATING","input_tokens":999}
        \\{"type":"PLANNER_RESPONSE","status":"DONE","input_tokens":"invalid","cache_read_tokens":0,"output_tokens":5}
        \\{broken
    ;
    var stream = std.io.fixedBufferStream(log);
    var cache: SessionCache = .{};
    try appendSessionStats(stream.reader(), &cache);
    const stats = cache.stats;
    try std.testing.expectEqual(@as(usize, 1), stats.compactions);
    try std.testing.expectEqual(@as(usize, 4), stats.requests);
    try std.testing.expectEqual(@as(usize, 2), stats.recorded);
    const base = try renderMetrics(a, .{}, null, "", 0);
    const wide = try appendSessionMetrics(a, base, stats, 300);
    try std.testing.expect(std.mem.indexOf(u8, wide, "Compact: 1 | Log: 2K tok (2/4) | S.Cache: 50.0%") != null);
    const narrow = try appendSessionMetrics(a, base, stats, 70);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "Compact: 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "Log:") == null);
    const missing = try appendSessionMetrics(a, base, null, 300);
    try std.testing.expect(std.mem.indexOf(u8, missing, "Compact: --") != null);
    const context = try renderMetrics(a, .{ .total_input_tokens = 123000, .context_window_size = 256000 }, null, "", 0);
    for ([_]?SessionStats{ stats, null }) |s| {
        const small = try appendSessionMetrics(a, context, s, 60);
        try std.testing.expect(visibleLen(small) <= 60);
        try std.testing.expectEqualStrings(context, small);
    }
}

test "session cache follows appends, partial lines, truncation and replacement" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile("transcript.jsonl", .{ .read = true });
    defer file.close();
    const reply = "{\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"input_tokens\":100,\"cache_read_tokens\":900,\"output_tokens\":100}\n";
    const checkpoint = "{\"type\":\"CHECKPOINT\",\"status\":\"DONE\"}\n";
    try file.writeAll(reply);
    const first = try updateSessionStats(file, null);
    try std.testing.expectEqual(@as(usize, 1), first.stats.requests);
    try std.testing.expectEqual(@as(i64, 900), first.stats.cached);
    try std.testing.expectEqualDeep(first, try updateSessionStats(file, first));

    try file.seekFromEnd(0);
    try file.writeAll(checkpoint[0..10]);
    const partial = try updateSessionStats(file, first);
    try std.testing.expectEqual(first.offset, partial.offset);
    try std.testing.expectEqualDeep(first.stats, partial.stats);
    try file.seekFromEnd(0);
    try file.writeAll(checkpoint[10..]);
    const appended = try updateSessionStats(file, partial);
    try std.testing.expectEqual(@as(usize, 2), appended.stats.requests);
    try std.testing.expectEqual(@as(usize, 1), appended.stats.compactions);
    try std.testing.expectEqualDeep(appended, try updateSessionStats(file, appended));

    try file.setEndPos(0);
    try file.seekTo(0);
    try file.writeAll(checkpoint);
    const truncated = try updateSessionStats(file, appended);
    try std.testing.expectEqual(@as(usize, 1), truncated.stats.requests);
    try std.testing.expectEqual(@as(usize, 0), truncated.stats.recorded);

    const replacement = try tmp.dir.createFile("replacement.jsonl", .{ .read = true });
    defer replacement.close();
    try replacement.writeAll(reply);
    try tmp.dir.rename("replacement.jsonl", "transcript.jsonl");
    const replaced = try updateSessionStats(replacement, truncated);
    try std.testing.expectEqual(@as(usize, 1), replaced.stats.recorded);
    try std.testing.expectEqual(@as(usize, 0), replaced.stats.compactions);

    // Truncation may be followed by enough writes to exceed the old size.
    try replacement.setEndPos(0);
    try replacement.seekTo(0);
    for (0..4) |_| try replacement.writeAll(checkpoint);
    const regrown = try updateSessionStats(replacement, replaced);
    try std.testing.expectEqual(@as(usize, 4), regrown.stats.compactions);
    try std.testing.expectEqual(@as(usize, 0), regrown.stats.recorded);
}
