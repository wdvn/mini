//! lib/http_request.zig — Centralized HTTP client for the entire mini-agent.
//!
//! All components needing to send HTTP requests (tools/http.zig, AI backends, ...)
//! call through this module instead of setting up std.http.Client independently.
//!
//! ## Main API
//!   - `fetch(alloc, io, .{...})` → `Response { status, headers, body, truncated }`
//!   - `postStream(alloc, io, .{...}, on_chunk, userdata)` → status u32 —
//!     streams chunk-by-chunk for SSE/NDJSON (replaces legacy backends/sse.zig).
//!   - `parseMethod`, `parseHeadersJson`, `parseHeadersKv`, `formatResponseText`
//!     — shared helpers.
//!
//! ## Design
//!   - Uses Zig std's std.http.Client, zero external dependencies.
//!   - Response body reads at most `max_body_size` (default 30KB) — prevents overflowing
//!     AI context window; truncated portion is dropped and flagged in `truncated`.
//!   - Status, headers, and body are clearly separated in `Response` struct so caller
//!     (JS binding `mini.http`) returns JSON object with proper semantics, avoiding
//!     leaking headers into body like the old version.
//!   - Response headers maintain raw trimmed lines — sufficient for tool protocol.
//!
//! ## Testing
//!   - `zig build test` runs integration tests with local HTTP server built from
//!     std.Io.net (no external network required, deterministic and non-flaky).

const std = @import("std");
const Allocator = std.mem.Allocator;
const posix = std.posix;
const net = std.Io.net;
const signals = @import("../core/signals.zig");

/// Default body limit: 30KB — consistent with legacy tool protocol.
pub const DEFAULT_MAX_BODY_SIZE: usize = 30 * 1024;

/// Default timeout for full request (connect + transfer): 60s.
pub const DEFAULT_TIMEOUT_S: u32 = 60;

// ---------------------------------------------------------------------------
// Request / Response
// ---------------------------------------------------------------------------

/// Parameters for `fetch`. All fields are optional except `url`.
pub const Options = struct {
    url: []const u8,
    method: []const u8 = "GET",
    body: ?[]const u8 = null,
    /// JSON object string like `{"Key":"Value",...}` — parsed with `parseHeadersJson`.
    headers_json: ?[]const u8 = null,
    /// Limit of response body to read. Default DEFAULT_MAX_BODY_SIZE.
    max_body_size: usize = DEFAULT_MAX_BODY_SIZE,
    /// Overall request timeout (seconds). Default DEFAULT_TIMEOUT_S.
    timeout_s: u32 = DEFAULT_TIMEOUT_S,
};

/// Structured HTTP request result.
/// All slices belong to caller's `alloc` — freed via `deinit`.
pub const Response = struct {
    status: u16,
    /// Status reason phrase (e.g. "OK", "Not Found"). May be empty.
    reason: []const u8,
    /// Raw trimmed header lines in "Name: Value" format (excluding status line).
    headers: []const Header,
    /// Body (truncated at max_body_size if exceeded).
    body: []u8,
    /// Actual bytes of body received from server (including discarded portion).
    total_body_bytes: usize,
    /// true if body was truncated due to exceeding max_body_size.
    truncated: bool,
    /// Base memory pointer allocated by fetch — deinit frees this buffer (headers_out
    /// is also merged here, see fetch).
    intern_base: ?[]u8 = null,
    /// Dedicated allocation for Header array (pointing into intern_base).
    intern_headers: ?[]Response.Header = null,

    pub const Header = struct {
        name: []const u8,
        value: []const u8,
    };

    /// Find header by name (case-insensitive). Returns value or null.
    pub fn getHeader(self: *const Response, name: []const u8) ?[]const u8 {
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    /// Free all memory belonging to Response.
    pub fn deinit(self: *Response, alloc: Allocator) void {
        if (self.intern_headers) |h| alloc.free(h);
        if (self.intern_base) |p| alloc.free(p);
        self.* = undefined;
    }
};

// ---------------------------------------------------------------------------
// Shared helpers
// ---------------------------------------------------------------------------

/// Parse method string → std.http.Method. Case-insensitive.
/// Returns error.InvalidMethod if unrecognized.
pub fn parseMethod(method: []const u8) !std.http.Method {
    var buf: [16]u8 = undefined;
    if (method.len > buf.len) return error.InvalidMethod;
    const upper = std.ascii.upperString(&buf, method);
    return std.meta.stringToEnum(std.http.Method, upper) orelse error.InvalidMethod;
}

/// Parse JSON object string `{"K":"V",...}` into Header list.
/// This is a simple parser: key/value must be strings without complex nesting
/// (tool input from LLM is always in this shape). Returns error if JSON is malformed.
pub fn parseHeadersJson(alloc: Allocator, headers_json: []const u8) ![]std.http.Header {
    var list = std.ArrayList(std.http.Header).empty;
    errdefer list.deinit(alloc);

    var i: usize = 0;
    // Skip leading whitespace
    while (i < headers_json.len and std.ascii.isWhitespace(headers_json[i])) : (i += 1) {}
    if (i >= headers_json.len or headers_json[i] != '{') return error.InvalidHeadersJson;
    i += 1;

    while (i < headers_json.len) {
        // Skip whitespace and comma
        while (i < headers_json.len and (std.ascii.isWhitespace(headers_json[i]) or headers_json[i] == ',')) : (i += 1) {}
        if (i >= headers_json.len) break;
        if (headers_json[i] == '}') break;

        if (headers_json[i] != '"') return error.InvalidHeadersJson;
        const key = try parseJsonString(alloc, headers_json, &i);
        defer alloc.free(key);

        // skip whitespace + colon
        while (i < headers_json.len and (std.ascii.isWhitespace(headers_json[i]) or headers_json[i] == ':')) : (i += 1) {}
        if (i >= headers_json.len or headers_json[i] != '"') return error.InvalidHeadersJson;
        const val = try parseJsonString(alloc, headers_json, &i);
        defer alloc.free(val);

        try list.append(alloc, .{ .name = try alloc.dupe(u8, key), .value = try alloc.dupe(u8, val) });
    }

    return list.toOwnedSlice(alloc);
}

/// Read JSON string starting at s[i] == '"'. Advance i past closing quote.
/// Supports escapes: \" \\ \/ \b \f \n \r \t \uXXXX.
fn parseJsonString(alloc: Allocator, s: []const u8, i: *usize) ![]u8 {
    std.debug.assert(s[i.*] == '"');
    i.* += 1;
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);

    while (i.* < s.len) {
        const c = s[i.*];
        if (c == '"') {
            i.* += 1;
            return out.toOwnedSlice(alloc);
        }
        if (c == '\\') {
            i.* += 1;
            if (i.* >= s.len) return error.InvalidHeadersJson;
            const esc = s[i.*];
            i.* += 1;
            switch (esc) {
                '"' => try out.append(alloc, '"'),
                '\\' => try out.append(alloc, '\\'),
                '/' => try out.append(alloc, '/'),
                'b' => try out.append(alloc, 0x08),
                'f' => try out.append(alloc, 0x0C),
                'n' => try out.append(alloc, '\n'),
                'r' => try out.append(alloc, '\r'),
                't' => try out.append(alloc, '\t'),
                'u' => {
                    if (i.* + 4 > s.len) return error.InvalidHeadersJson;
                    const cp = std.fmt.parseInt(u21, s[i.* .. i.* + 4], 16) catch return error.InvalidHeadersJson;
                    i.* += 4;
                    var utf8_buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &utf8_buf) catch return error.InvalidHeadersJson;
                    try out.appendSlice(alloc, utf8_buf[0..n]);
                },
                else => return error.InvalidHeadersJson,
            }
        } else {
            try out.append(alloc, c);
            i.* += 1;
        }
    }
    return error.InvalidHeadersJson; // missing closing quote
}

fn isRelevantResponseHeader(name: []const u8) bool {
    // PSEUDOCODE: Keep only headers useful for API debugging/pagination/rate limits;
    // drop noisy security/CDN/CORS headers that bloat LLM context.
    const allowlist = [_][]const u8{
        "content-type",
        "content-length",
        "location",
        "retry-after",
        "x-ratelimit-remaining",
        "x-ratelimit-reset",
        "etag",
        "last-modified",
        "link",
        "www-authenticate",
        "content-disposition",
    };
    for (allowlist) |allowed| {
        if (std.ascii.eqlIgnoreCase(name, allowed)) return true;
    }
    return false;
}

/// Format Response as text for tool protocol (status, headers, blank, body).
/// Used by executeTool in http_request and tools needing plain text output.
pub fn formatResponseText(alloc: Allocator, res: *const Response) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    const w = &out;

    try w.appendSlice(alloc, "HTTP ");
    var num_buf: [8]u8 = undefined;
    const num = std.fmt.bufPrint(&num_buf, "{d}", .{res.status}) catch "???";
    try w.appendSlice(alloc, num);
    if (res.reason.len > 0) {
        try w.append(alloc, ' ');
        try w.appendSlice(alloc, res.reason);
    }
    try w.append(alloc, '\n');

    for (res.headers) |h| {
        if (!isRelevantResponseHeader(h.name)) continue;
        try w.appendSlice(alloc, h.name);
        try w.appendSlice(alloc, ": ");
        try w.appendSlice(alloc, h.value);
        try w.append(alloc, '\n');
    }
    try w.append(alloc, '\n');
    try w.appendSlice(alloc, res.body);
    if (res.truncated) {
        const omitted = res.total_body_bytes - res.body.len;
        var tr_buf: [48]u8 = undefined;
        const tr = std.fmt.bufPrint(&tr_buf, "\n... [truncated {d} bytes]", .{omitted}) catch "";
        try w.appendSlice(alloc, tr);
    }

    return out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// Fetch — core
// ---------------------------------------------------------------------------

/// Send HTTP request and return structured Response.
///
/// Memory note: entire Response is housed in ONE single allocation
/// (internal arena) → caller only needs to call `res.deinit(alloc)`.
pub fn fetch(alloc: Allocator, io: std.Io, opts: Options) !Response {
    var client = std.http.Client{
        .allocator = alloc,
        .io = io,
    };
    defer client.deinit();

    // Pre-warm TLS state the way std does for direct https: rescan CA
    // bundle + set `now`. Without this, http requests redirected 301 →
    // https will panic "attempt to use null value" in Tls.create (unwrapping
    // `client.now.?` on connect).
    initTlsState(&client, io);

    return fetchWithClient(alloc, &client, opts);
}

/// Initialize `now` + `ca_bundle` for client (mirroring tls: logic in
/// std.http.Client.connect — std only runs this branch when root URL is https).
fn initTlsState(client: *std.http.Client, io: std.Io) void {
    if (std.http.Client.disable_tls) return;
    client.now = std.Io.Clock.real.now(io);
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(client.allocator);
    bundle.rescan(client.allocator, io, client.now.?) catch {
        // Failed to load CA → leave empty, TLS will return CertificateBundleLoadFailure
        // instead of crashing; http connections will still work normally.
        return;
    };
    std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &bundle);
}

/// Whether to prefer IPv4 when establishing connections.
///
/// Defaults to enabled. Set `MINI_FORCE_IPV4=0` / `false` / `off` to restore
/// std's default "race every resolved address" behaviour.
fn preferIpv4() bool {
    const raw = std.c.getenv("MINI_FORCE_IPV4") orelse return true;
    const v = std.mem.span(raw);
    return !(std.mem.eql(u8, v, "0") or
        std.ascii.eqlIgnoreCase(v, "false") or
        std.ascii.eqlIgnoreCase(v, "off") or
        std.ascii.eqlIgnoreCase(v, "no"));
}

/// Best-effort IPv4 pre-connect to work around blackholed IPv6 routes.
///
/// Problem: some networks advertise a global IPv6 default route that cannot
/// actually reach the internet (a "IPv6 blackhole"). std's `HostName.connect`
/// races *all* resolved addresses and may pick the IPv6 path, whose TCP connect
/// succeeds but whose TLS handshake then stalls/fails — surfacing as
/// `error.TlsInitializationFailed` after a long timeout. This intermittently
/// kills an AI act (and thus the CodeAct it was about to emit).
///
/// Fix: resolve the URL host to an A record and eagerly acquire an IPv4
/// connection, keeping the original host name for TLS SNI / certificate
/// verification and for the HTTP `Host` header. The acquired connection is
/// handed to `client.request` (via `RequestOptions.connection`) so std reuses
/// it instead of racing the broken IPv6 address again.
///
/// Returns `null` when disabled, when the host has no IPv4 address, when the
/// host is already an IP literal, or on any error — callers then fall back to
/// std's default connection logic (IPv6-only hosts keep working).
const CONNECT_BUDGET_MS: i64 = 10_000;
const CONNECT_POLL_MS: i64 = 100;

/// Poll slice for the SSE idle-receive watchdog (ms). Keeps idle-poll Ctrl+C
/// latency bounded: between slices the interrupt flag is re-checked.
const STREAM_WATCHDOG_POLL_MS: i64 = 100;

fn resolveFirstIpv4(io: std.Io, host_name: net.HostName, port: u16) ?net.Ip4Address {
    // PSEUDOCODE:
    // 1. Lookup IPv4 addresses for host_name and port
    // 2. Iterate queue results and return first IP4 address found
    var results_buf: [16]net.HostName.LookupResult = undefined;
    var results: std.Io.Queue(net.HostName.LookupResult) = .init(&results_buf);
    host_name.lookup(io, &results, .{ .port = port, .family = .ip4 }) catch return null;

    var ip4: ?net.Ip4Address = null;
    while (results.getOne(io)) |res| {
        switch (res) {
            .address => |addr| {
                if (ip4 == null) switch (addr) {
                    .ip4 => |v| ip4 = v,
                    else => {},
                };
            },
            .canonical_name => {},
        }
    } else |_| {}
    return ip4;
}

/// Bounded, interruptible IPv4 reachability probe on the calling thread.
///
/// Opens a non-blocking socket, starts `connect()`, and polls for completion
/// in CONNECT_POLL_MS slices, checking `signals.isInterrupted()` and the
/// deadline after each slice. Every exit path closes the probe fd.
///
/// PSEUDOCODE:
/// 1. socket(AF_INET, SOCK_STREAM|NONBLOCK|CLOEXEC, TCP); any error → fall
///    back to std (`null`), preserving legacy behaviour.
/// 2. start connect: SUCCESS/ALREADY/ISCONN → route reachable; INPROGRESS →
///    poll loop; anything else → close + fall back (`null`).
/// 3. poll loop: interrupt → error.Interrupted; deadline → error.ConnectTimeout;
///    fd writable → SO_ERROR == 0 ? close + return null (reachable; std's own
///    connect will now be fast) : close + return null (fall back).
fn probeIpv4Reachable(
    target: ConnectTarget,
    budget_ms: i64,
) ConnectOutcome!void {
    // 1. Open the probe socket.
    const flags: u32 = posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC;
    const rc = std.c.socket(posix.AF.INET, flags, posix.IPPROTO.TCP);
    switch (std.c.errno(rc)) {
        .SUCCESS => {},
        else => return, // unsupported platform combination — let std handle it.
    }
    const fd = rc;
    defer _ = std.c.close(fd);

    // PSEUDOCODE:
    // 1. target.addr4 stores the dotted-quad IPv4 bytes already in network byte order.
    // 2. Bitcast target.addr4 ([4]u8) directly to u32 without endianness distortion,
    //    matching std.Io.Threaded.address4ToPosix (.addr = @bitCast(a.bytes)).
    // 3. Convert target.port (native host byte order) to big-endian network byte order.
    // 4. Construct std.c.sockaddr.in with port and addr.
    var sa: std.c.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, target.port),
        .addr = @bitCast(target.addr4),
    };
    const sa_ptr: *const std.c.sockaddr = @ptrCast(&sa);
    const len: std.c.socklen_t = @sizeOf(std.c.sockaddr.in);
    const conn_rc = std.c.connect(fd, sa_ptr, len);
    switch (std.c.errno(conn_rc)) {
        .SUCCESS, .ALREADY, .ISCONN => return, // reachable
        .INPROGRESS => {}, // continue to poll
        else => return, // hard failure — let std produce its own error
    }

    // 3. Poll until established, interrupted, or the budget expires.
    var pfd: [1]std.c.pollfd = .{.{
        .fd = fd,
        .events = @intCast(std.c.POLL.OUT | std.c.POLL.ERR | std.c.POLL.HUP),
        .revents = 0,
    }};
    const deadline = budgetMsNow() + budget_ms;
    while (true) {
        if (signals.isInterrupted()) return error.Interrupted;
        if (budgetMsNow() >= deadline) return error.ConnectTimeout;
        const poll_rc = std.c.poll(&pfd, 1, @intCast(CONNECT_POLL_MS));
        if (poll_rc < 0) return; // poll error — fall back to std
        if (poll_rc > 0) {
            // The connect attempt has finished (success or failure). std will do
            // the real connect: immediate when the route is live, a fast
            // failure-class error otherwise — so we can simply hand off here.
            return;
        }
        // rc == 0: still connecting; loop back to re-check interrupt/budget.
    }
}

/// Resolve the IPv4 address the reachability probe will dial, and any early-exit
/// reason. Returns `null` (meaning "fall back to std") only for conditions that
/// are NOT interrupt/timeout — those must propagate as errors.
pub const ConnectTarget = struct {
    ip_str: [net.HostName.max_len]u8,
    ip_len: usize,
    /// Binary IPv4 address bytes (network order), used by the reachability probe.
    addr4: [4]u8,
    port: u16,
    protocol: std.http.Client.Protocol,
    host_name: net.HostName,

    /// Dotted-quad bytes actually in use (tests build targets without DNS).
    pub fn ip_buf_slice(self: *const ConnectTarget) []const u8 {
        return self.ip_str[0..self.ip_len];
    }
};

/// True for addresses the reachability probe must not touch.
///
/// Loopback connects cannot blackhole: the kernel resolves them locally, so a
/// dead port returns `ECONNREFUSED` immediately and a live port completes
/// immediately. There is nothing to bound, and probing anyway would open a
/// throwaway TCP connection to every `127.0.0.1:port` endpoint — which is the
/// exact shape of the deployment's LLM proxy (`MINI_LLM_URL=http://127.0.0.1:8080`),
/// and of the integration tests' one-shot servers. A phantom `accept()` there is
/// observable spam at best and a wasted connection slot at worst.
fn isProbeExempt(addr4: [4]u8) bool {
    // 127.0.0.0/8
    return addr4[0] == 127;
}

pub fn resolveConnectTarget(
    io: std.Io,
    uri: std.Uri,
    host_buf: *[net.HostName.max_len]u8,
) ?ConnectTarget {
    // PSEUDOCODE:
    // 1. IPv4 preference and TLS support gate the whole pre-connect path.
    // 2. IP-literal hosts (LAN/proxy endpoints, e.g. http://10.255.255.1:8080)
    //    skip DNS but MUST still get the bounded probe: build the target
    //    straight from the literal. Host *names* go through resolution.
    // 3. Loopback is exempt — it cannot blackhole (see `isProbeExempt`).
    // 4. Resolve the first A record and render it as a dotted quad.
    if (!preferIpv4()) return null;

    const protocol = std.http.Client.Protocol.fromUri(uri) orelse return null;
    if (protocol == .tls and std.http.Client.disable_tls) return null;

    const host_name = uri.getHost(host_buf) catch return null;

    const port: u16 = uri.port orelse switch (protocol) {
        .plain => 80,
        .tls => 443,
    };

    // IPv4 literal: no DNS, but the probe is exactly what this path needs. A
    // blackholed literal address is the *most* common shape for a hanging
    // connect (LAN/proxy endpoints), and skipping the probe here meant the
    // kernel's full SYN-retry window (~127s) applied with Ctrl+C unobserved.
    if (net.IpAddress.parseIp4(host_name.bytes, port)) |ip| {
        // Loopback needs no probe, and probing it would add a phantom
        // connection to a local endpoint.
        if (isProbeExempt(ip.ip4.bytes)) return null;

        var target = ConnectTarget{
            .ip_str = undefined,
            .ip_len = 0,
            .addr4 = ip.ip4.bytes,
            .port = port,
            .protocol = protocol,
            .host_name = host_name,
        };
        @memcpy(target.ip_str[0..host_name.bytes.len], host_name.bytes);
        target.ip_len = host_name.bytes.len;
        return target;
    } else |_| {}

    // IPv6 literals cannot use the IPv4 reachability probe, so fall back to
    // std's own connect (unchanged legacy behaviour).
    if (net.IpAddress.parseIp6(host_name.bytes, port)) |_| return null else |_| {}

    const addr = resolveFirstIpv4(io, host_name, port) orelse return null;

    // Same exemption for host names that resolve to loopback (`localhost`).
    const resolved: [4]u8 = .{ addr.bytes[0], addr.bytes[1], addr.bytes[2], addr.bytes[3] };
    if (isProbeExempt(resolved)) return null;

    var target = ConnectTarget{
        .ip_str = undefined,
        .ip_len = 0,
        .addr4 = resolved,
        .port = port,
        .protocol = protocol,
        .host_name = host_name,
    };
    const s = std.fmt.bufPrint(&target.ip_str, "{d}.{d}.{d}.{d}", .{
        addr.bytes[0], addr.bytes[1], addr.bytes[2], addr.bytes[3],
    }) catch return null;
    target.ip_len = s.len;
    return target;
}

/// Interruptible IPv4 pre-connect.
///
/// Zig 0.16.0 offers no bounded connect: `ConnectTcpOptions.timeout` is declared
/// but never read, and the POSIX backend `@panic`s if one is passed
/// (`std/Io/Threaded.zig: netConnectIpPosix`). A blackholed route therefore blocks
/// in `connect(2)` for the kernel's full SYN-retry window (~127s at
/// `tcp_syn_retries=6`), during which `signals.interrupted` is never observed and
/// Ctrl+C appears to do nothing.
///
/// Fix: run a bounded, interruptible reachability probe on the calling thread
/// (non-blocking `socket` + `connect` + `poll` slices), then hand off to std's
/// own `connectTcpOptions`. The probe returns as soon as the user interrupts
/// (or the budget expires) instead of inheriting the kernel retry window.
///
/// PSEUDOCODE:
/// 1. Short-circuit if already interrupted (no socket opened, nothing leaked).
/// 2. Resolve the connect target; return `null` to fall back for non-interrupt
///    reasons only.
/// 3. Probe reachability in CONNECT_POLL_MS slices, checking
///    `signals.isInterrupted()` and the deadline each slice.
/// 4. On interrupt/timeout: return the error (probe fd already closed).
/// 5. On success: hand off to `connectTcpOptions`, which now completes fast
///    since the route is proven reachable. A failed connect falls back to
///    std's error path so behaviour is unchanged from before.
pub fn preconnectIpv4Interruptible(
    client: *std.http.Client,
    uri: std.Uri,
) ConnectOutcome!?*std.http.Client.Connection {
    return preconnectIpv4InterruptibleBudget(client, uri, CONNECT_BUDGET_MS);
}

pub const ConnectOutcome = error{ Interrupted, ConnectTimeout };

/// Same as `preconnectIpv4Interruptible` with an explicit connect budget in ms.
pub fn preconnectIpv4InterruptibleBudget(
    client: *std.http.Client,
    uri: std.Uri,
    budget_ms: i64,
) ConnectOutcome!?*std.http.Client.Connection {
    // PSEUDOCODE (see `preconnectIpv4Interruptible` for the full rationale):
    // 1. Already interrupted? Return immediately — no socket, no leak.
    // 2. Resolve target; `null` means "fall back to std" (not an error).
    // 3. Probe reachability; interrupt/timeout propagate as errors.
    // 4. Hand off to std's connectTcpOptions (fast now; fall back on failure).
    if (signals.isInterrupted()) return error.Interrupted;

    const io = client.io;
    var host_buf: [net.HostName.max_len]u8 = undefined;
    const target = resolveConnectTarget(io, uri, &host_buf) orelse return null;

    // TLS needs `now` + CA bundle warmed before `Tls.create` runs.
    if (client.now == null) initTlsState(client, io);

    return connectTargetInterruptible(client, target, budget_ms);
}

/// Interruptible IPv4 pre-connect: probe reachability within `budget_ms`,
/// then hand off to std's own `connectTcpOptions`.
///
/// std 0.16.0's POSIX connect is blocking and has no timeout (passing one
/// panics in `netConnectIpPosix`), so on a blackholed route it sits inside
/// `connect(2)` for the kernel's full SYN-retry window (~127s at
/// `tcp_syn_retries=6`) with no chance to observe Ctrl+C. The probe (raw
/// non-blocking socket + poll slices) keeps the call bounded: on interrupt or
/// budget expiry it returns the error; on success it returns a ready
/// connection (std's connect then completes immediately, since the route is
/// proven reachable).
///
/// PSEUDOCODE:
/// 1. Run the bounded reachability probe (interrupt/timeout propagate).
/// 2. Acquire a connection via std's connectTcpOptions — fast now, and errors
///    out cleanly if the probe result raced (server went down mid-flight).
pub fn connectTargetInterruptible(
    client: *std.http.Client,
    target: ConnectTarget,
    budget_ms: i64,
) ConnectOutcome!?*std.http.Client.Connection {
    probeIpv4Reachable(target, budget_ms) catch |err| return err;

    return client.connectTcpOptions(.{
        .host = .{ .bytes = target.ip_buf_slice() },
        .port = target.port,
        .protocol = target.protocol,
        .proxied_host = target.host_name,
        .proxied_port = target.port,
    }) catch null; // Real connect failed — preserve legacy fall-back behaviour.
}

fn budgetMsNow() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(ts.nsec, 1000000);
}

fn sendRequestBody(req: *std.http.Client.Request, body: ?[]const u8) !void {
    // PSEUDOCODE:
    // 1. If body is non-empty, set content-length, write body unflushed, end, and flush
    // 2. Otherwise dispatch bodiless request — but only for methods that carry no
    //    body; for POST/PUT/PATCH/DELETE an empty body must still be sent with a
    //    content-length: 0 header (std asserts !requestHasBody() inside sendBodiless).
    const payload = if (body) |b| b else "";
    if (req.method.requestHasBody()) {
        if (payload.len > 0) {
            req.transfer_encoding = .{ .content_length = payload.len };
            var req_body = try req.sendBodyUnflushed(&.{});
            try req_body.writer.writeAll(payload);
            try req_body.end();
            try req.connection.?.flush();
            return;
        }
        // Body-bearing method with empty body → send explicit content-length: 0.
        req.transfer_encoding = .{ .content_length = 0 };
        var req_body = try req.sendBodyUnflushed(&.{});
        try req_body.end();
        try req.connection.?.flush();
        return;
    }
    try req.sendBodiless();
}

fn collectResponseHeaders(alloc: Allocator, response: anytype, header_list: *std.ArrayList(Response.Header)) !void {
    if (response.head.bytes.len == 0) return;
    var it = response.head.iterateHeaders();
    while (it.next()) |h| {
        try header_list.append(alloc, .{
            .name = try alloc.dupe(u8, h.name),
            .value = try alloc.dupe(u8, h.value),
        });
    }
}

fn readLimitedResponseBody(alloc: Allocator, r: anytype, max_body_size: usize, resp_body: *std.ArrayList(u8)) !usize {
    // PSEUDOCODE:
    // 1. Read chunks from reader until EOF or signal interruption
    // 2. Append up to max_body_size to resp_body
    // 3. Return total bytes received
    var chunk_buf: [4096]u8 = undefined;
    var total_bytes: usize = 0;
    while (true) {
        if (signals.isInterrupted()) return error.Interrupted;
        const n = r.readSliceShort(&chunk_buf) catch |e| {
            if (resp_body.items.len > 0) break;
            return e;
        };
        if (signals.isInterrupted()) return error.Interrupted;
        if (n == 0) break;
        total_bytes += n;
        if (resp_body.items.len < max_body_size) {
            const to_copy = @min(n, max_body_size - resp_body.items.len);
            try resp_body.appendSlice(alloc, chunk_buf[0..to_copy]);
        }
    }
    return total_bytes;
}

fn packResponse(
    alloc: Allocator,
    status: u16,
    reason: []const u8,
    headers: []const Response.Header,
    body: []const u8,
    total_bytes: usize,
) !Response {
    // PSEUDOCODE:
    // 1. Calculate combined length for reason, headers, and body
    // 2. Allocate base slice and copy data sequentially
    // 3. Return constructed Response
    var headers_flat_len: usize = 0;
    for (headers) |h| headers_flat_len += h.name.len + h.value.len;
    const total_len = reason.len + headers_flat_len + body.len;

    const base = try alloc.alloc(u8, total_len);
    errdefer alloc.free(base);

    var off: usize = 0;
    @memcpy(base[off .. off + reason.len], reason);
    const reason_out = base[off .. off + reason.len];
    off += reason.len;

    const headers_out = try alloc.alloc(Response.Header, headers.len);
    errdefer alloc.free(headers_out);
    for (headers, 0..) |h, idx| {
        @memcpy(base[off .. off + h.name.len], h.name);
        const name_out = base[off .. off + h.name.len];
        off += h.name.len;
        @memcpy(base[off .. off + h.value.len], h.value);
        const value_out = base[off .. off + h.value.len];
        off += h.value.len;
        headers_out[idx] = .{ .name = name_out, .value = value_out };
    }

    @memcpy(base[off .. off + body.len], body);
    const body_out = base[off .. off + body.len];

    return .{
        .status = status,
        .reason = reason_out,
        .headers = headers_out,
        .body = body_out,
        .total_body_bytes = total_bytes,
        .truncated = total_bytes > body.len,
        .intern_base = base,
        .intern_headers = headers_out,
    };
}

const ExtraHeaders = struct {
    headers: []std.http.Header,
    owned: bool,

    pub fn deinit(self: ExtraHeaders, alloc: Allocator) void {
        if (!self.owned) return;
        for (self.headers) |h| {
            alloc.free(h.name);
            alloc.free(h.value);
        }
        alloc.free(self.headers);
    }
};

fn resolveExtraHeaders(alloc: Allocator, headers_json: ?[]const u8) !ExtraHeaders {
    if (headers_json) |hj| {
        return .{ .headers = try parseHeadersJson(alloc, hj), .owned = true };
    }
    return .{ .headers = &.{}, .owned = false };
}

/// Like `fetch` but uses existing client (reuses connection pool, caller manages deinit).
pub fn fetchWithClient(alloc: Allocator, client: *std.http.Client, opts: Options) !Response {
    // PSEUDOCODE:
    // 1. Parse method, headers, and construct request
    // 2. Send request body and receive response head
    // 3. Read body with limit and pack into contiguous response
    const http_method = try parseMethod(opts.method);
    const extra = try resolveExtraHeaders(alloc, opts.headers_json);
    defer extra.deinit(alloc);

    const uri = try std.Uri.parse(opts.url);
    var req = try client.request(http_method, uri, .{
        .extra_headers = extra.headers,
        .headers = .{ .accept_encoding = .omit },
        .keep_alive = false,
        .connection = try preconnectIpv4Interruptible(client, uri),
    });
    defer req.deinit();

    try sendRequestBody(&req, opts.body);

    var redirect_buffer: [4096]u8 = undefined;
    var response = try req.receiveHead(&redirect_buffer);
    const status: u16 = @intFromEnum(response.head.status);
    // `response.head.reason` points into the connection's read buffer, which is
    // overwritten once the body is consumed via `response.reader()` below. Own a
    // stable copy before reading the body (freed after packResponse copies it).
    const reason = try alloc.dupe(u8, response.head.reason);
    defer alloc.free(reason);

    var header_list = std.ArrayList(Response.Header).empty;
    defer {
        for (header_list.items) |h| {
            alloc.free(h.name);
            alloc.free(h.value);
        }
        header_list.deinit(alloc);
    }
    try collectResponseHeaders(alloc, response, &header_list);

    var resp_body = std.ArrayList(u8).empty;
    defer resp_body.deinit(alloc);

    var transfer_buf: [4096]u8 = undefined;
    const r = response.reader(&transfer_buf);
    const total_bytes = try readLimitedResponseBody(alloc, r, opts.max_body_size, &resp_body);

    return try packResponse(alloc, status, reason, header_list.items, resp_body.items, total_bytes);
}

pub const DownloadResult = struct {
    status: u16,
    total_bytes: usize,
    error_message: ?[]const u8 = null,
};

fn streamResponseBodyToFile(io: std.Io, r: anytype, file: std.Io.File, max_size: usize) !usize {
    // PSEUDOCODE:
    // 1. Loop reading chunks into 16KB buffer
    // 2. Check signal interruption and max_size
    // 3. Write streaming all to file
    var chunk_buf: [16 * 1024]u8 = undefined;
    var total_bytes: usize = 0;
    while (true) {
        if (signals.isInterrupted()) return error.Interrupted;
        const n = r.readSliceShort(&chunk_buf) catch |e| {
            if (total_bytes > 0) break;
            return e;
        };
        if (signals.isInterrupted()) return error.Interrupted;
        if (n == 0) break;
        total_bytes += n;
        if (total_bytes > max_size) {
            return error.FileTooLarge;
        }
        try file.writeStreamingAll(io, chunk_buf[0..n]);
    }
    return total_bytes;
}

fn readErrorMessage(alloc: Allocator, r: anytype) !?[]const u8 {
    var err_buf: [2048]u8 = undefined;
    const n = r.readSliceShort(&err_buf) catch 0;
    return if (n > 0) try alloc.dupe(u8, err_buf[0..n]) else null;
}

/// Download an HTTP resource directly into a file on disk in chunks.
/// Avoids loading large bodies (e.g. 200MB video) into memory buffers.
pub fn downloadToFile(
    alloc: Allocator,
    io: std.Io,
    opts: Options,
    target_path: []const u8,
) !DownloadResult {
    // PSEUDOCODE:
    // 1. Set up client, TLS state, headers and request
    // 2. Send request body and receive head
    // 3. If non-2xx status, return error message
    // 4. Create target file and stream body chunks to disk
    var client = std.http.Client{ .allocator = alloc, .io = io };
    defer client.deinit();
    initTlsState(&client, io);

    const http_method = try parseMethod(opts.method);
    const extra = try resolveExtraHeaders(alloc, opts.headers_json);
    defer extra.deinit(alloc);

    const uri = try std.Uri.parse(opts.url);
    var req = try client.request(http_method, uri, .{
        .extra_headers = extra.headers,
        .headers = .{ .accept_encoding = .omit },
        .keep_alive = false,
        .connection = try preconnectIpv4Interruptible(&client, uri),
    });
    defer req.deinit();

    try sendRequestBody(&req, opts.body);

    var redirect_buffer: [4096]u8 = undefined;
    var response = try req.receiveHead(&redirect_buffer);
    const status: u16 = @intFromEnum(response.head.status);

    var transfer_buf: [4096]u8 = undefined;
    const r = response.reader(&transfer_buf);

    if (status < 200 or status >= 300) {
        const msg = try readErrorMessage(alloc, r);
        return DownloadResult{ .status = status, .total_bytes = 0, .error_message = msg };
    }

    const cwd = std.Io.Dir.cwd();
    const file = try cwd.createFile(io, target_path, .{});
    defer file.close(io);

    const total_bytes = try streamResponseBodyToFile(io, r, file, opts.max_body_size);
    return DownloadResult{ .status = status, .total_bytes = total_bytes };
}

// ---------------------------------------------------------------------------
// postStream — streaming for SSE / NDJSON (AI backends)
// ---------------------------------------------------------------------------

/// Callback receiving each data chunk from HTTP response (streaming).
/// `chunk` is a temporary slice — must be copied if retained.
/// `userdata` is a pointer to caller's context struct.
pub const StreamChunkFn = *const fn (chunk: []const u8, userdata: *anyopaque) void;

/// Options for streaming POST (similar to legacy sse.post).
pub const StreamOptions = struct {
    /// Full URL (http:// or https://).
    url: []const u8,
    /// Headers in "Key: Value" format.
    headers: []const []const u8 = &.{},
    /// POST body (JSON string).
    body: []const u8 = "",
    /// Total timeout (seconds). Default: 120.
    timeout_secs: u32 = 120,
    /// Idle (stall) watchdog: abort recv if no bytes arrive for this many
    /// seconds. Kernel-level SO_RCVTIMEO; 0 = disabled.
    idle_timeout_secs: u32 = 0,
    /// Out flag: set true when the stream was aborted by the idle watchdog
    /// after partial data was already received (partial content preserved).
    out_idle_aborted: ?*bool = null,
    /// Out flag: set true when the stream hit the total wall-clock deadline
    /// (`timeout_secs`) rather than going idle (#42).
    out_deadline_exceeded: ?*bool = null,
    /// Out param: populated with the received HTTP status code as soon as the
    /// response head is parsed, so callers preserve e.g. 200 on stream timeout.
    out_http_code: ?*u32 = null,
};

/// Parse list of headers in "Key: Value" format → []std.http.Header (duplicated).
pub fn parseHeadersKv(alloc: Allocator, headers: []const []const u8) ![]std.http.Header {
    var list = std.ArrayList(std.http.Header).empty;
    errdefer list.deinit(alloc);
    for (headers) |hdr| {
        if (std.mem.indexOfScalar(u8, hdr, ':')) |idx| {
            const name = std.mem.trim(u8, hdr[0..idx], " \t");
            const value = std.mem.trim(u8, hdr[idx + 1 ..], " \t");
            if (name.len == 0) continue;
            try list.append(alloc, .{
                .name = try alloc.dupe(u8, name),
                .value = try alloc.dupe(u8, value),
            });
        }
    }
    return list.toOwnedSlice(alloc);
}

fn freeHeadersKv(alloc: Allocator, headers: []std.http.Header) void {
    for (headers) |h| {
        alloc.free(h.name);
        alloc.free(h.value);
    }
    alloc.free(headers);
}

fn calculateStreamDeadline(opts: StreamOptions) i64 {
    // PSEUDOCODE:
    // 1. Honour the caller's total wall-clock budget `timeout_secs` directly.
    // 2. Do NOT shrink it by `idle_timeout_secs * 6`: the idle watchdog guards
    //    stalled streams independently; a tighter idle window must not cut
    //    short a live, actively streaming generation (#42).
    const start_ms = budgetMsNow();
    return start_ms + @as(i64, @intCast(opts.timeout_secs)) * 1000;
}

const StreamWatchdogStatus = enum {
    ready,
    idle_timeout,
    deadline_exceeded,
};

/// Interruptible idle-receive wait on the stream socket.
///
/// Polls in STREAM_WATCHDOG_POLL_MS slices (instead of one blocking poll for
/// the whole idle window) so a Ctrl+C during an idle stream is observed within
/// ~100ms. The caller tracks the last-data timestamp via `last_data_ms`,
/// which is reset whenever bytes are (re-)received.
///
/// PSEUDOCODE:
/// 1. No watch fd, or idle detector disabled → ready.
/// 2. Bytes already buffered → idle timer just refreshed; ready.
/// 3. Else loop: interrupt → error.Interrupted; wall-clock deadline hit →
///    .deadline_exceeded; idle deadline hit → .idle_timeout; poll one slice;
///    ready (prc > 0) → refresh idle timer, .ready.
fn checkStreamWatchdog(
    watch_fd: ?posix.socket_t,
    idle_timeout_secs: u32,
    buffered_len: usize,
    deadline_ms: i64,
    last_data_ms: *i64,
) !StreamWatchdogStatus {
    const fd = watch_fd orelse return .ready;
    if (idle_timeout_secs == 0) return .ready;
    if (buffered_len > 0) {
        last_data_ms.* = budgetMsNow();
        return .ready;
    }

    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const idle_deadline = last_data_ms.* + @as(i64, @intCast(idle_timeout_secs)) * 1000;
    while (true) {
        if (signals.isInterrupted()) return error.Interrupted;
        const now = budgetMsNow();
        if (now >= deadline_ms) return .deadline_exceeded;
        if (now >= idle_deadline) return .idle_timeout;
        const wait_ms: i64 = @min(
            STREAM_WATCHDOG_POLL_MS,
            @min(idle_deadline - now, deadline_ms - now),
        );
        const prc = try posix.poll(&fds, @as(i32, @intCast(wait_ms)));
        if (prc > 0) {
            last_data_ms.* = budgetMsNow();
            return .ready;
        }
        // prc == 0: slice elapsed with no data — re-check interrupt/deadlines.
    }
}

fn streamResponseLoop(
    r: anytype,
    watch_fd: ?posix.socket_t,
    opts: StreamOptions,
    deadline_ms: i64,
    expected_body_len: ?u64,
    on_chunk: StreamChunkFn,
    userdata: *anyopaque,
) !void {
    // PSEUDOCODE:
    // 1. Loop checking signals and wall-clock deadline (distinct from idle timeout).
    // 2. Interruptible idle-poll (STREAM_WATCHDOG_POLL_MS slices) when empty.
    // 3. Peek greedy chunk; break on complete EOF, reject truncated fixed-length bodies.
    // 4. Invoke on_chunk, count body bytes, and refresh last-data timestamp.
    var received_len: u64 = 0;
    var last_data_ms = budgetMsNow();
    while (true) {
        if (signals.isInterrupted()) return error.Interrupted;

        const now_ms = budgetMsNow();
        if (now_ms >= deadline_ms) {
            if (opts.out_deadline_exceeded) |flag| flag.* = true;
            return error.StreamDeadlineExceeded;
        }

        switch (try checkStreamWatchdog(
            watch_fd,
            opts.idle_timeout_secs,
            r.bufferedLen(),
            deadline_ms,
            &last_data_ms,
        )) {
            .ready => {},
            .deadline_exceeded => {
                if (opts.out_deadline_exceeded) |flag| flag.* = true;
                return error.StreamDeadlineExceeded;
            },
            .idle_timeout => {
                if (opts.out_idle_aborted) |flag| flag.* = true;
                return error.StreamIdleTimeout;
            },
        }

        const chunk = r.peekGreedy(1) catch |e| switch (e) {
            error.EndOfStream => {
                if (expected_body_len) |expected| {
                    if (received_len < expected) return error.EndOfStream;
                }
                break;
            },
            else => return e,
        };
        if (signals.isInterrupted()) return error.Interrupted;
        if (chunk.len == 0) break;
        on_chunk(chunk, userdata);
        received_len += @intCast(chunk.len);
        r.toss(chunk.len);
        last_data_ms = budgetMsNow();
    }
}

fn sendPostStreamBody(req: *std.http.Client.Request, body: []const u8) !void {
    req.transfer_encoding = .{ .content_length = body.len };
    var req_body = try req.sendBodyUnflushed(&.{});
    if (body.len > 0) {
        try req_body.writer.writeAll(body);
    }
    try req_body.end();
    try req.connection.?.flush();
}

/// Send HTTP POST and stream response chunk-by-chunk via `on_chunk` callback.
/// Returns HTTP status code. Used for SSE/NDJSON across AI backends.
pub fn postStream(
    alloc: Allocator,
    io: std.Io,
    opts: StreamOptions,
    on_chunk: StreamChunkFn,
    userdata: *anyopaque,
) !u32 {
    // PSEUDOCODE:
    // 1. Setup client, TLS state, headers and POST request
    // 2. Send body and receive response head
    // 3. Resolve socket fd for idle detector and compute deadline
    // 4. Stream response chunks via callback and return status code
    var client = std.http.Client{
        .allocator = alloc,
        .io = io,
    };
    defer client.deinit();
    initTlsState(&client, io);

    const extra_headers = try parseHeadersKv(alloc, opts.headers);
    defer freeHeadersKv(alloc, extra_headers);

    const uri = try std.Uri.parse(opts.url);
    var req = try client.request(.POST, uri, .{
        .extra_headers = extra_headers,
        .headers = .{ .accept_encoding = .omit },
        .keep_alive = false,
        .connection = try preconnectIpv4Interruptible(&client, uri),
    });
    defer req.deinit();

    try sendPostStreamBody(&req, opts.body);

    var redirect_buffer: [4096]u8 = undefined;
    var response = try req.receiveHead(&redirect_buffer);
    const status_code: u32 = @intFromEnum(response.head.status);
    if (opts.out_http_code) |code_ptr| code_ptr.* = status_code;

    var transfer_buf: [4096]u8 = undefined;
    const r = response.reader(&transfer_buf);

    const watch_fd: ?posix.socket_t = if (opts.idle_timeout_secs > 0)
        (if (req.connection) |conn| conn.stream_reader.stream.socket.handle else null)
    else
        null;

    const deadline_ms = calculateStreamDeadline(opts);
    try streamResponseLoop(r, watch_fd, opts, deadline_ms, response.head.content_length, on_chunk, userdata);

    return status_code;
}

// ---------------------------------------------------------------------------
// Tests — unit + integration with local HTTP server (std.Io.net)
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Helper: set the global interrupt flag after a delay (Ctrl+C simulation).
fn interruptAfterMs(ms: i64) void {
    var ts: std.c.timespec = .{ .sec = @divTrunc(ms, 1000), .nsec = @mod(ms, 1000) * std.time.ns_per_ms };
    _ = std.c.nanosleep(&ts, &ts);
    signals.setInterrupted(true);
}

/// Context for test server running on separate thread: reads 1 request, writes 1 response.
const TestServerCtx = struct {
    io: std.Io,
    port: u16,
    /// Response bytes server will send (raw HTTP/1.1, NOT chunked).
    response: []const u8,
    /// Number of requests to serve before exiting.
    max_requests: u32,
    /// Raw request received (to assert method/path/body).
    received: std.ArrayList(u8),
    received_mutex: std.Io.Mutex = .init,
    done: std.Io.Event = .unset,

    fn run(self: *TestServerCtx) void {
        self.serve() catch |e| {
            std.debug.print("[test-server] error: {s}\n", .{@errorName(e)});
        };
        self.done.set(self.io);
    }

    fn serve(self: *TestServerCtx) !void {
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", self.port);
        var server = try addr.listen(self.io, .{ .reuse_address = true });
        defer server.deinit(self.io);

        var served: u32 = 0;
        while (served < self.max_requests) : (served += 1) {
            var stream = try server.accept(self.io);
            defer stream.close(self.io);

            var read_buf: [16384]u8 = undefined;
            var s_reader = stream.reader(self.io, &read_buf);
            var write_buf: [16384]u8 = undefined;
            var s_writer = stream.writer(self.io, &write_buf);

            // Read request: head + body until full content-length.
            const head = s_reader.interface.peekGreedy(1) catch break;
            const content_len: usize = blk: {
                if (std.mem.indexOf(u8, head, "content-length:")) |p| {
                    const line_end = std.mem.indexOfPos(u8, head, p, "\r\n") orelse head.len;
                    const val = std.mem.trim(u8, head[p + 16 .. line_end], " ");
                    break :blk std.fmt.parseInt(usize, val, 10) catch 0;
                }
                break :blk 0;
            };
            var have: usize = 0;
            if (std.mem.indexOf(u8, head, "\r\n\r\n")) |bs| have = head.len - bs - 4;
            while (have < content_len) {
                const more = s_reader.interface.peekGreedy(1) catch break;
                const bs = std.mem.indexOf(u8, more, "\r\n\r\n") orelse continue;
                const new_have = more.len - bs - 4;
                if (new_have <= have) break;
                have = new_have;
            }

            {
                try self.received_mutex.lock(self.io);
                defer self.received_mutex.unlock(self.io);
                self.received.appendSlice(testing.allocator, head) catch {};
            }

            try s_writer.interface.writeAll(self.response);
            try s_writer.interface.flush();
        }
    }
};

/// Helper: bind ephemeral port, return actual port (immediately unbind for reuse).
fn ephemeralPort(io: std.Io) !u16 {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var s = try addr.listen(io, .{ .reuse_address = true });
    defer s.deinit(io);
    return s.socket.address.getPort();
}

/// Run fetch with test server. Manages thread lifecycle + cleanup.
const FetchHarness = struct {
    ctx: TestServerCtx,
    thread: ?std.Thread,
    io: std.Io,

    fn init(io: std.Io, response: []const u8, max_requests: u32) !FetchHarness {
        return .{
            .ctx = .{
                .io = io,
                .port = try ephemeralPort(io),
                .response = response,
                .max_requests = max_requests,
                .received = std.ArrayList(u8).empty,
            },
            .thread = null,
            .io = io,
        };
    }

    fn start(self: *FetchHarness) !void {
        self.thread = try std.Thread.spawn(.{}, TestServerCtx.run, .{&self.ctx});
    }

    fn url(self: *const FetchHarness, alloc: Allocator, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}{s}", .{ self.ctx.port, path });
    }

    fn deinit(self: *FetchHarness) void {
        self.ctx.done.waitUncancelable(self.io);
        if (self.thread) |t| t.join();
        self.ctx.received.deinit(testing.allocator);
    }
};

// -------------------------------------------------------------------------
// Unit tests: parseMethod
// -------------------------------------------------------------------------

test "parseMethod: valid + case-insensitive" {
    try testing.expectEqual(std.http.Method.GET, try parseMethod("GET"));
    try testing.expectEqual(std.http.Method.GET, try parseMethod("get"));
    try testing.expectEqual(std.http.Method.POST, try parseMethod("post"));
    try testing.expectEqual(std.http.Method.DELETE, try parseMethod("Delete"));
    try testing.expectEqual(std.http.Method.PATCH, try parseMethod("PATCH"));
    try testing.expectEqual(std.http.Method.HEAD, try parseMethod("HEAD"));
    try testing.expectEqual(std.http.Method.OPTIONS, try parseMethod("options"));
    try testing.expectEqual(std.http.Method.PUT, try parseMethod("PUT"));
}

test "parseMethod: invalid format" {
    try testing.expectError(error.InvalidMethod, parseMethod("BREW"));
    try testing.expectError(error.InvalidMethod, parseMethod(""));
    try testing.expectError(error.InvalidMethod, parseMethod("TOOLONGMETHODXX"));
}

// -------------------------------------------------------------------------
// Unit tests: parseHeadersJson
// -------------------------------------------------------------------------

fn freeHeaders(alloc: Allocator, headers: []std.http.Header) void {
    for (headers) |h| {
        alloc.free(h.name);
        alloc.free(h.value);
    }
    alloc.free(headers);
}

test "parseHeadersJson: simple object" {
    const alloc = testing.allocator;
    const headers = try parseHeadersJson(alloc, "{\"User-Agent\":\"test\",\"Accept\":\"text/html\"}");
    defer freeHeaders(alloc, headers);
    try testing.expectEqual(@as(usize, 2), headers.len);
    try testing.expectEqualStrings("User-Agent", headers[0].name);
    try testing.expectEqualStrings("test", headers[0].value);
    try testing.expectEqualStrings("Accept", headers[1].name);
    try testing.expectEqualStrings("text/html", headers[1].value);
}

test "parseHeadersJson: flexible whitespace + empty object" {
    const alloc = testing.allocator;
    const h1 = try parseHeadersJson(alloc, "  { \"X-A\" : \"1\" }  ");
    defer freeHeaders(alloc, h1);
    try testing.expectEqual(@as(usize, 1), h1.len);
    try testing.expectEqualStrings("X-A", h1[0].name);

    const empty = try parseHeadersJson(alloc, "{}");
    defer freeHeaders(alloc, empty);
    try testing.expectEqual(@as(usize, 0), empty.len);
}

test "parseHeadersJson: escape sequences" {
    const alloc = testing.allocator;
    const headers = try parseHeadersJson(alloc,
        \\{"X-A":"va\"lue","X-B":"line1\nline2","X-C":"tab\there","X-D":"\\slash\/","X-E":"\u0041\u1EA7"}
    );
    defer freeHeaders(alloc, headers);
    try testing.expectEqual(@as(usize, 5), headers.len);
    try testing.expectEqualStrings("va\"lue", headers[0].value);
    try testing.expectEqualStrings("line1\nline2", headers[1].value);
    try testing.expectEqualStrings("tab\there", headers[2].value);
    try testing.expectEqualStrings("\\slash/", headers[3].value);
    try testing.expectEqualStrings("Aầ", headers[4].value);
}

test "parseHeadersJson: UTF-8 preserved" {
    const alloc = testing.allocator;
    const headers = try parseHeadersJson(alloc, "{\"X-Custom\":\"tiếng Việt 🇻🇳\"}");
    defer freeHeaders(alloc, headers);
    try testing.expectEqualStrings("tiếng Việt 🇻🇳", headers[0].value);
}

test "parseHeadersJson: invalid input" {
    const alloc = testing.allocator;
    try testing.expectError(error.InvalidHeadersJson, parseHeadersJson(alloc, "not json"));
    try testing.expectError(error.InvalidHeadersJson, parseHeadersJson(alloc, "[1,2]"));
    try testing.expectError(error.InvalidHeadersJson, parseHeadersJson(alloc, "{\"a\":1}"));
    try testing.expectError(error.InvalidHeadersJson, parseHeadersJson(alloc, "{\"a\":\"unclosed"));
}

// -------------------------------------------------------------------------
// Unit tests: formatResponseText + Response.getHeader
// -------------------------------------------------------------------------

test "formatResponseText: status + headers + body + truncate note" {
    const alloc = testing.allocator;
    var res = Response{
        .status = 404,
        .reason = "Not Found",
        .headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        .body = @constCast("nothing here"), // 12 bytes
        .total_body_bytes = 100,
        .truncated = true,
    };
    defer res.deinit(alloc);

    const text = try formatResponseText(alloc, &res);
    defer alloc.free(text);

    try testing.expect(std.mem.startsWith(u8, text, "HTTP 404 Not Found\n"));
    try testing.expect(std.mem.indexOf(u8, text, "content-type: text/plain\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n\nnothing here") != null);
    // omitted = total_body_bytes - body.len = 100 - 12 = 88
    try testing.expect(std.mem.indexOf(u8, text, "... [truncated 88 bytes]") != null);
}

test "formatResponseText: 200 without truncation" {
    const alloc = testing.allocator;
    var res = Response{
        .status = 200,
        .reason = "OK",
        .headers = &.{},
        .body = @constCast("hello"),
        .total_body_bytes = 5,
        .truncated = false,
    };
    defer res.deinit(alloc);

    const text = try formatResponseText(alloc, &res);
    defer alloc.free(text);
    try testing.expectEqualStrings("HTTP 200 OK\n\nhello", text);
}

test "formatResponseText: filters noisy security/CDN headers while keeping semantic headers" {
    const alloc = testing.allocator;
    var res = Response{
        .status = 200,
        .reason = "OK",
        .headers = &.{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Content-Security-Policy", .value = "default-src 'none'" },
            .{ .name = "Access-Control-Allow-Origin", .value = "*" },
            .{ .name = "X-GitHub-Request-Id", .value = "abc-123" },
            .{ .name = "Strict-Transport-Security", .value = "max-age=31536000" },
            .{ .name = "Vary", .value = "Accept-Encoding" },
            .{ .name = "Location", .value = "https://example.com/next" },
            .{ .name = "Retry-After", .value = "5" },
            .{ .name = "Link", .value = "<https://api.example.com?page=2>; rel=\"next\"" },
        },
        .body = @constCast("{}"),
        .total_body_bytes = 2,
        .truncated = false,
    };
    defer res.deinit(alloc);

    const text = try formatResponseText(alloc, &res);
    defer alloc.free(text);

    try testing.expect(std.mem.indexOf(u8, text, "Content-Type: application/json\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Location: https://example.com/next\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Retry-After: 5\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Link: <https://api.example.com?page=2>; rel=\"next\"\n") != null);

    try testing.expect(std.mem.indexOf(u8, text, "Content-Security-Policy") == null);
    try testing.expect(std.mem.indexOf(u8, text, "Access-Control-Allow-Origin") == null);
    try testing.expect(std.mem.indexOf(u8, text, "X-GitHub-Request-Id") == null);
    try testing.expect(std.mem.indexOf(u8, text, "Strict-Transport-Security") == null);
    try testing.expect(std.mem.indexOf(u8, text, "Vary:") == null);
}

test "Response.getHeader: case-insensitive" {
    var res = Response{
        .status = 200,
        .reason = "OK",
        .headers = &.{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "X-Custom", .value = "abc" },
        },
        .body = @constCast(""),
        .total_body_bytes = 0,
        .truncated = false,
    };
    defer res.deinit(testing.allocator);

    try testing.expectEqualStrings("application/json", res.getHeader("content-type").?);
    try testing.expectEqualStrings("application/json", res.getHeader("CONTENT-TYPE").?);
    try testing.expectEqualStrings("abc", res.getHeader("x-custom").?);
    try testing.expect(res.getHeader("x-missing") == null);
}

// -------------------------------------------------------------------------
// Integration tests: fetch with local HTTP server
// -------------------------------------------------------------------------

test "fetch GET: separated status/headers/body — regression bug body mixed with headers" {
    const alloc = testing.allocator;
    const io = testing.io;

    const response =
        "HTTP/1.1 200 OK\r\n" ++
        "content-type: application/json\r\n" ++
        "x-custom: hello\r\n" ++
        "content-length: 28\r\n" ++
        "\r\n" ++
        "{\"msg\":\"xin chào 🇻🇳\"}"; // 28 bytes UTF-8 (flag = 4+4 codepoints)

    var h = try FetchHarness.init(io, response, 1);
    defer h.deinit();
    try h.start();

    const u = try h.url(alloc, "/test");
    defer alloc.free(u);

    var res = fetch(alloc, io, .{ .url = u, .timeout_s = 10 }) catch |e| {
        h.deinit();
        return e;
    };
    defer res.deinit(alloc);

    try testing.expectEqual(@as(u16, 200), res.status);
    try testing.expectEqualStrings("OK", res.reason);
    try testing.expectEqualStrings("application/json", res.getHeader("Content-Type").?);
    try testing.expectEqualStrings("hello", res.getHeader("X-Custom").?);
    // Body must ONLY be body — old bug returned status line + headers inside body
    try testing.expectEqualStrings("{\"msg\":\"xin chào 🇻🇳\"}", res.body);
    try testing.expect(!res.truncated);
    try testing.expectEqual(@as(usize, 28), res.total_body_bytes);
}

test "fetch POST: send body + custom headers, server receives complete" {
    const alloc = testing.allocator;
    const io = testing.io;

    const response =
        "HTTP/1.1 201 Created\r\n" ++
        "content-length: 7\r\n" ++
        "\r\n" ++
        "created";

    var h = try FetchHarness.init(io, response, 1);
    defer h.deinit();
    try h.start();

    const u = try h.url(alloc, "/api/items");
    defer alloc.free(u);

    var res = fetch(alloc, io, .{
        .url = u,
        .method = "POST",
        .body = "{\"name\":\"test item\",\"qty\":3}",
        .headers_json = "{\"Content-Type\":\"application/json\",\"X-Trace-Id\":\"abc-123\"}",
        .timeout_s = 10,
    }) catch {
        h.deinit();
        return error.TestUnexpectedResult;
    };
    defer res.deinit(alloc);

    try testing.expectEqual(@as(u16, 201), res.status);
    try testing.expectEqualStrings("created", res.body);

    // Assert request received by server
    try h.ctx.received_mutex.lock(h.io);
    defer h.ctx.received_mutex.unlock(h.io);
    const req = h.ctx.received.items;
    try testing.expect(std.mem.startsWith(u8, req, "POST /api/items HTTP/1.1"));
    try testing.expect(std.mem.indexOf(u8, req, "content-type: application/json") != null or
        std.mem.indexOf(u8, req, "Content-Type: application/json") != null);
    try testing.expect(std.mem.indexOf(u8, req, "x-trace-id: abc-123") != null or
        std.mem.indexOf(u8, req, "X-Trace-Id: abc-123") != null);
    try testing.expect(std.mem.endsWith(u8, req, "{\"name\":\"test item\",\"qty\":3}"));
}

test "fetch POST: empty/null body sends content-length 0 (no sendBodiless panic)" {
    // Regression: body-bearing methods (POST/PUT/PATCH/DELETE) with a null or
    // empty body must NOT fall through to sendBodiless() — std asserts
    // !method.requestHasBody() there and panics/aborts the process.
    const alloc = testing.allocator;
    const io = testing.io;

    const response =
        "HTTP/1.1 200 OK\r\n" ++
        "content-length: 2\r\n" ++
        "\r\n" ++
        "ok";

    var h = try FetchHarness.init(io, response, 1);
    defer h.deinit();
    try h.start();

    const u = try h.url(alloc, "/api/search");
    defer alloc.free(u);

    // body = null  → must still succeed (previously crashed)
    var res = fetch(alloc, io, .{
        .url = u,
        .method = "POST",
        .body = null,
        .timeout_s = 10,
    }) catch {
        h.deinit();
        return error.TestUnexpectedResult;
    };
    defer res.deinit(alloc);

    try testing.expectEqual(@as(u16, 200), res.status);
    try testing.expectEqualStrings("ok", res.body);

    try h.ctx.received_mutex.lock(h.io);
    defer h.ctx.received_mutex.unlock(h.io);
    const req = h.ctx.received.items;
    try testing.expect(std.mem.startsWith(u8, req, "POST /api/search HTTP/1.1"));
    try testing.expect(std.mem.indexOf(u8, req, "content-length: 0") != null);
}

test "fetch GET 404: correct status, error body still readable" {
    const alloc = testing.allocator;
    const io = testing.io;

    const response =
        "HTTP/1.1 404 Not Found\r\n" ++
        "content-length: 9\r\n" ++
        "\r\n" ++
        "not found";

    var h = try FetchHarness.init(io, response, 1);
    defer h.deinit();
    try h.start();

    const u = try h.url(alloc, "/missing");
    defer alloc.free(u);

    var res = fetch(alloc, io, .{ .url = u, .timeout_s = 10 }) catch {
        h.deinit();
        return error.TestUnexpectedResult;
    };
    defer res.deinit(alloc);

    try testing.expectEqual(@as(u16, 404), res.status);
    try testing.expectEqualStrings("Not Found", res.reason);
    try testing.expectEqualStrings("not found", res.body);
}

test "fetch: empty body (content-length 0)" {
    const alloc = testing.allocator;
    const io = testing.io;

    const response =
        "HTTP/1.1 204 No Content\r\n" ++
        "content-length: 0\r\n" ++
        "\r\n";

    var h = try FetchHarness.init(io, response, 1);
    defer h.deinit();
    try h.start();

    const u = try h.url(alloc, "/empty");
    defer alloc.free(u);

    var res = fetch(alloc, io, .{ .url = u, .timeout_s = 10 }) catch {
        h.deinit();
        return error.TestUnexpectedResult;
    };
    defer res.deinit(alloc);

    try testing.expectEqual(@as(u16, 204), res.status);
    try testing.expectEqual(@as(usize, 0), res.body.len);
    try testing.expect(!res.truncated);
}

test "fetch: truncation when body exceeds max_body_size" {
    const alloc = testing.allocator;
    const io = testing.io;

    // Body 100 bytes 'a', max_body_size = 10 → retain only 10
    var body: [100]u8 = undefined;
    @memset(&body, 'a');

    var response_buf: [256]u8 = undefined;
    const response = try std.fmt.bufPrint(&response_buf, "HTTP/1.1 200 OK\r\ncontent-length: 100\r\n\r\n{s}", .{body[0..]});

    var h = try FetchHarness.init(io, response, 1);
    defer h.deinit();
    try h.start();

    const u = try h.url(alloc, "/big");
    defer alloc.free(u);

    var res = fetch(alloc, io, .{ .url = u, .max_body_size = 10, .timeout_s = 10 }) catch {
        h.deinit();
        return error.TestUnexpectedResult;
    };
    defer res.deinit(alloc);

    try testing.expectEqual(@as(u16, 200), res.status);
    try testing.expectEqual(@as(usize, 10), res.body.len);
    try testing.expect(res.truncated);
    try testing.expectEqual(@as(usize, 100), res.total_body_bytes);
}

test "fetch: invalid scheme/host URL returns error" {
    const alloc = testing.allocator;
    const io = testing.io;
    // Malformed URL → error from Uri.parse
    try testing.expectError(error.InvalidFormat, fetch(alloc, io, .{ .url = "not a url" }));
    // Non-existent host → connection error
    const r = fetch(alloc, io, .{ .url = "http://127.0.0.1:1/", .timeout_s = 5 });
    try testing.expectError(error.ConnectionRefused, r);
}

// -------------------------------------------------------------------------
// Integration tests: postStream (streaming SSE)
// -------------------------------------------------------------------------

const StreamAccumCtx = struct {
    buf: std.ArrayList(u8),
    chunks: usize,

    fn onChunk(chunk: []const u8, userdata: *anyopaque) void {
        const self: *StreamAccumCtx = @ptrCast(@alignCast(userdata));
        self.buf.appendSlice(testing.allocator, chunk) catch {};
        self.chunks += 1;
    }
};

test "postStream: SSE stream receives all chunks + status" {
    const alloc = testing.allocator;
    const io = testing.io;

    const response =
        "HTTP/1.1 200 OK\r\n" ++
        "content-type: text/event-stream\r\n" ++
        "content-length: 27\r\n" ++
        "\r\n" ++
        "data: a\n\ndata: b\n\ndata: c\n\n";

    var h = try FetchHarness.init(io, response, 1);
    defer h.deinit();
    try h.start();

    const u = try h.url(alloc, "/v1/stream");
    defer alloc.free(u);

    var ctx = StreamAccumCtx{ .buf = .empty, .chunks = 0 };
    defer ctx.buf.deinit(alloc);

    const status = postStream(alloc, io, .{
        .url = u,
        .body = "{\"q\":1}",
        .headers = &.{"Content-Type: application/json"},
        .timeout_secs = 10,
    }, StreamAccumCtx.onChunk, &ctx) catch {
        h.deinit();
        return error.TestUnexpectedResult;
    };

    try testing.expectEqual(@as(u32, 200), status);
    try testing.expectEqualStrings("data: a\n\ndata: b\n\ndata: c\n\n", ctx.buf.items);
    try testing.expect(ctx.chunks >= 1);
}

test "postStream: truncated Content-Length stream is a transport error" {
    const alloc = testing.allocator;
    const io = testing.io;

    // The server announces more body bytes than it sends, then closes the socket.
    const response =
        "HTTP/1.1 200 OK\r\n" ++
        "content-type: text/event-stream\r\n" ++
        "content-length: 64\r\n" ++
        "\r\n" ++
        "data: partial\n\n";

    var h = try FetchHarness.init(io, response, 1);
    defer h.deinit();
    try h.start();

    const u = try h.url(alloc, "/v1/stream");
    defer alloc.free(u);

    var ctx = StreamAccumCtx{ .buf = .empty, .chunks = 0 };
    defer ctx.buf.deinit(alloc);

    const result = postStream(alloc, io, .{
        .url = u,
        .body = "{\"q\":1}",
        .headers = &.{"Content-Type: application/json"},
        .timeout_secs = 10,
    }, StreamAccumCtx.onChunk, &ctx);

    try testing.expectError(error.EndOfStream, result);
    try testing.expectEqualStrings("data: partial\n\n", ctx.buf.items);
}

/// Epoch milliseconds via raw clock (Zig 0.16 moved std.time.milliTimestamp).
fn testMilliTimestamp() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(ts.nsec, 1000000);
}

/// Server that sends a partial response then holds the connection open and
/// silent, for testing the stream stall watchdog.
const SilentServerCtx = struct {
    io: std.Io,
    port: u16,
    response: []const u8,
    ready: std.Io.Event = .unset,
    done: std.Io.Event = .unset,

    fn run(self: *SilentServerCtx) void {
        self.serve() catch {};
        self.done.set(self.io);
    }

    fn serve(self: *SilentServerCtx) !void {
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", self.port);
        var server = try addr.listen(self.io, .{ .reuse_address = true });
        defer server.deinit(self.io);
        self.ready.set(self.io);
        var stream = try server.accept(self.io);
        defer stream.close(self.io);
        // Read client request head
        var read_buf: [8192]u8 = undefined;
        var s_reader = stream.reader(self.io, &read_buf);
        _ = s_reader.interface.peekGreedy(1) catch {};
        // Send partial response
        var write_buf: [8192]u8 = undefined;
        var s_writer = stream.writer(self.io, &write_buf);
        try s_writer.interface.writeAll(self.response);
        try s_writer.interface.flush();
        // Hold the connection open well past the client's idle window (1s).
        var ts: std.c.timespec = .{ .sec = 3, .nsec = 0 };
        _ = std.c.nanosleep(&ts, &ts);
    }
};

test "postStream: idle watchdog aborts silent stream with partial data" {
    const alloc = testing.allocator;
    const io = testing.io;

    // Valid SSE headers + one data line, then nothing — the server goes silent.
    const response =
        "HTTP/1.1 200 OK\r\n" ++
        "content-type: text/event-stream\r\n" ++
        "\r\n" ++
        "data: partial\n\n";

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var bind_server = try addr.listen(io, .{ .reuse_address = true });
    const port = bind_server.socket.address.getPort();
    bind_server.deinit(io);

    var srv = SilentServerCtx{ .io = io, .port = port, .response = response };
    const thread = try std.Thread.spawn(.{}, SilentServerCtx.run, .{&srv});
    defer thread.join();
    defer srv.done.wait(io) catch {};
    try srv.ready.wait(io);

    const u = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1/stream", .{port});
    defer alloc.free(u);

    var ctx = StreamAccumCtx{ .buf = .empty, .chunks = 0 };
    defer ctx.buf.deinit(alloc);

    var idle_aborted = false;
    const start_ms = testMilliTimestamp();
    const result = postStream(alloc, io, .{
        .url = u,
        .body = "{\"q\":1}",
        .headers = &.{"Content-Type: application/json"},
        .timeout_secs = 30,
        .idle_timeout_secs = 1,
        .out_idle_aborted = &idle_aborted,
    }, StreamAccumCtx.onChunk, &ctx);

    const elapsed = testMilliTimestamp() - start_ms;

    // Idle detector must fire: error returned, flag set, partial data preserved.
    try testing.expectError(error.StreamIdleTimeout, result);
    try testing.expect(idle_aborted);
    try testing.expectEqualStrings("data: partial\n\n", ctx.buf.items);
    // Must abort well before a full-request timeout would (30s).
    try testing.expect(elapsed < 3 * std.time.ns_per_s / std.time.ns_per_ms);
}

test "postStream: idle stream responds to interrupt within one poll slice" {
    const alloc = testing.allocator;
    const io = testing.io;

    // Same silent stream, but with a LONG idle window: the bug would make
    // an interrupt wait the entire idle_timeout_secs before being observed.
    const response =
        "HTTP/1.1 200 OK\r\n" ++
        "content-type: text/event-stream\r\n" ++
        "\r\n" ++
        "data: partial\n\n";

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var bind_server = try addr.listen(io, .{ .reuse_address = true });
    const port = bind_server.socket.address.getPort();
    bind_server.deinit(io);

    var srv = SilentServerCtx{ .io = io, .port = port, .response = response };
    const server_thread = try std.Thread.spawn(.{}, SilentServerCtx.run, .{&srv});
    defer server_thread.join();
    defer srv.done.wait(io) catch {};
    try srv.ready.wait(io);

    const u = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1/stream", .{port});
    defer alloc.free(u);

    var ctx = StreamAccumCtx{ .buf = .empty, .chunks = 0 };
    defer ctx.buf.deinit(alloc);

    // PSEUDOCODE:
    // 1. Clear the interrupt flag and record start.
    // 2. Simulate Ctrl+C 300ms in (interruptAfterMs sets the flag).
    // 3. The idle poll must observe the interrupt within ~100ms slices,
    //    returning error.Interrupted long before the 30s idle window.
    signals.setInterrupted(false);
    const interrupt_thread = try std.Thread.spawn(.{}, interruptAfterMs, .{300});

    var idle_aborted = false;
    const start_ms = testMilliTimestamp();
    const result = postStream(alloc, io, .{
        .url = u,
        .body = "{\"q\":1}",
        .headers = &.{"Content-Type: application/json"},
        .timeout_secs = 30,
        .idle_timeout_secs = 30,
        .out_idle_aborted = &idle_aborted,
    }, StreamAccumCtx.onChunk, &ctx);
    interrupt_thread.join();

    const elapsed = testMilliTimestamp() - start_ms;
    try testing.expectError(error.Interrupted, result);
    // Partial data already received is preserved.
    try testing.expectEqualStrings("data: partial\n\n", ctx.buf.items);
    // Interrupt honored within one poll slice of going idle (≈300ms + 100ms),
    // NOT the full 30s idle window.
    try testing.expect(elapsed < 2_000);
    signals.setInterrupted(false);
}

test "fetch: reason phrase preserved after large body read (invalidateStrings regression)" {
    // Regression: std's `response.reader()` invalidates `response.head` strings,
    // and the connection read buffer holding `head.reason` is overwritten as the
    // body is consumed. Copying `reason` before reading the body keeps the reason
    // phrase intact regardless of body size.
    const alloc = testing.allocator;
    const io = testing.io;
    const body_len = 200000;
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(alloc);
    try resp.appendSlice(alloc, "HTTP/1.1 200 Totally Fine Reason Phrase\r\ncontent-length: ");
    var numbuf: [16]u8 = undefined;
    const ns = try std.fmt.bufPrint(&numbuf, "{d}", .{body_len});
    try resp.appendSlice(alloc, ns);
    try resp.appendSlice(alloc, "\r\n\r\n");
    try resp.appendNTimes(alloc, 'A', body_len);

    var h = try FetchHarness.init(io, resp.items, 1);
    defer h.deinit();
    try h.start();

    const u = try h.url(alloc, "/big");
    defer alloc.free(u);

    var res = try fetch(alloc, io, .{ .url = u, .timeout_s = 10 });
    defer res.deinit(alloc);

    try testing.expectEqualStrings("Totally Fine Reason Phrase", res.reason);
}

test "calculateStreamDeadline honours timeout_secs without idle_timeout squeeze (#42)" {
    const before_ms = budgetMsNow();
    const deadline_ms = calculateStreamDeadline(.{
        .url = "http://127.0.0.1/v1",
        .timeout_secs = 600,
        .idle_timeout_secs = 15,
    });
    const delta_ms = deadline_ms - before_ms;
    // Previously @min(600, 15*6) squeezed this to 90_000 ms.
    try testing.expect(delta_ms >= 599_000);
    try testing.expect(delta_ms <= 605_000);
}

test "postStream: wall-clock deadline reports StreamDeadlineExceeded, not idle (#42)" {
    const alloc = testing.allocator;
    const io = testing.io;

    const response =
        "HTTP/1.1 200 OK\r\n" ++
        "content-type: text/event-stream\r\n" ++
        "\r\n" ++
        "data: partial\n\n";

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var bind_server = try addr.listen(io, .{ .reuse_address = true });
    const port = bind_server.socket.address.getPort();
    bind_server.deinit(io);

    var srv = SilentServerCtx{ .io = io, .port = port, .response = response };
    const server_thread = try std.Thread.spawn(.{}, SilentServerCtx.run, .{&srv});
    defer server_thread.join();
    defer srv.done.wait(io) catch {};
    try srv.ready.wait(io);

    const u = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1/stream", .{port});
    defer alloc.free(u);

    var ctx = StreamAccumCtx{ .buf = .empty, .chunks = 0 };
    defer ctx.buf.deinit(alloc);

    var idle_aborted = false;
    var deadline_exceeded = false;
    // Total deadline (1s) fires strictly before the 30s idle watchdog.
    const result = postStream(alloc, io, .{
        .url = u,
        .body = "{\"q\":1}",
        .headers = &.{"Content-Type: application/json"},
        .timeout_secs = 1,
        .idle_timeout_secs = 30,
        .out_idle_aborted = &idle_aborted,
        .out_deadline_exceeded = &deadline_exceeded,
    }, StreamAccumCtx.onChunk, &ctx);

    try testing.expectError(error.StreamDeadlineExceeded, result);
    try testing.expect(deadline_exceeded);
    try testing.expect(!idle_aborted);
    try testing.expectEqualStrings("data: partial\n\n", ctx.buf.items);
}
