//! test_connect_interrupt.zig — Regression test: Ctrl+C must not stall on a blackholed TCP connect.
//!
//! Background: `preconnectIpv4` performed a blocking `connectTcpOptions`, which
//! std 0.16.0 issues with no timeout (the `ConnectTcpOptions.timeout` field is
//! never read, and the POSIX backend panics if one is supplied). On a blackholed
//! route the kernel retries SYN per `tcp_syn_retries` (~127s at the default 6),
//! during which the executor thread never observed `signals.interrupted`.
//! Symptom: Ctrl+C appeared to do nothing for minutes.
//!
//! These tests pin the observable contract: once `signals.interrupted` is set (or
//! the connect budget expires), the call must return promptly instead of blocking
//! for the kernel retry window.
//!
//! 192.0.2.0/24 is RFC 5737 TEST-NET-1, guaranteed non-routable, so the connect
//! genuinely blackholes.
//!
//! Two entry points are covered:
//!   * `connectTargetInterruptible` — the probe itself, driven by a hand-built
//!     `ConnectTarget`.
//!   * `preconnectIpv4Interruptible` with a **literal-IP URL** — the end-to-end
//!     path a real config uses (`MINI_LLM_URL=http://10.255.255.1:8080/v1`).
//!     This one used to bail out of `resolveConnectTarget()` with `null`
//!     whenever the host was already an IP literal (issue #26), so the bounded
//!     probe was skipped entirely and `std`'s unbounded `connect(2)` inherited
//!     the kernel's ~127s SYN-retry window with Ctrl+C unobserved.

const std = @import("std");
const testing = std.testing;
const mini = @import("mini");
const http_request = mini.http_request;
const signals = mini.signals_mod;

/// Non-routable address (RFC 5737 TEST-NET-1).
const BLACKHOLE_IP = "192.0.2.1";

fn blackholeTarget() http_request.ConnectTarget {
    // Binary address of 192.0.2.1 (network order), used by the reachability probe.
    const addr4: [4]u8 = .{ 192, 0, 2, 1 };
    var t = http_request.ConnectTarget{
        .ip_str = undefined,
        .ip_len = 0,
        .addr4 = addr4,
        .port = 9,
        .protocol = .plain,
        .host_name = .{ .bytes = BLACKHOLE_IP },
    };
    t.ip_len = BLACKHOLE_IP.len;
    @memcpy(t.ip_str[0..t.ip_len], BLACKHOLE_IP);
    return t;
}

test "connect: interrupt makes connect return promptly instead of blocking on blackhole" {
    const io = testing.io;

    // Arrange: interrupt fires shortly after the connect starts, exactly as it
    // would when a user presses Ctrl+C mid-act.
    signals.setInterrupted(false);
    defer signals.setInterrupted(false);

    const interrupter = try std.Thread.spawn(.{}, struct {
        fn run() void {
            std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(200), .awake) catch {};
            signals.setInterrupted(true);
        }
    }.run, .{});
    defer interrupter.join();

    // NOTE: `client` is not deinit'd in this test (and on the production
    // abandon path) — the probe closes its own fd on every exit path, so no
    // resource is actually leaked.
    var client = std.http.Client{ .allocator = testing.allocator, .io = io };

    // Act: must abandon the in-flight connect probe and report the interrupt.
    const started = mini.utils.milliTimestamp();
    const result = http_request.connectTargetInterruptible(&client, blackholeTarget(), 60_000);
    const elapsed_ms = mini.utils.milliTimestamp() - started;

    // Assert: interrupted, and fast. A regression (blocking connect) would sit
    // here for ~127s, tripping `elapsed_ms` long before the runner gives up.
    try testing.expectError(error.Interrupted, result);
    try testing.expect(elapsed_ms < 5_000);
}

test "connect: budget expiry returns ConnectTimeout without waiting for the kernel" {
    const io = testing.io;

    signals.setInterrupted(false);
    defer signals.setInterrupted(false);

    var client = std.http.Client{ .allocator = testing.allocator, .io = io };

    // 1s budget: the blackholed route would keep the kernel in SYN retries
    // for ~126s, so only the budget can end this call before then.
    const started = mini.utils.milliTimestamp();
    const result = http_request.connectTargetInterruptible(&client, blackholeTarget(), 1_000);
    const elapsed_ms = mini.utils.milliTimestamp() - started;

    try testing.expectError(error.ConnectTimeout, result);
    try testing.expect(elapsed_ms < 5_000);
}

test "connect: pre-set interrupt short-circuits before the probe socket opens" {
    // Guards the flag check itself: a pre-set interrupt must be observed up
    // front, so no socket is opened and nothing is leaked.
    const io = testing.io;

    signals.setInterrupted(true);
    defer signals.setInterrupted(false);

    var client = std.http.Client{ .allocator = testing.allocator, .io = io };
    const uri = try std.Uri.parse("http://192.0.2.1:9/");

    try testing.expectError(error.Interrupted, http_request.preconnectIpv4Interruptible(&client, uri));
}

test "connect: reachable target succeeds promptly" {
    // PSEUDOCODE:
    // 1. Listen on ephemeral loopback address (127.0.0.1:0).
    // 2. Build ConnectTarget for 127.0.0.1:bound_port with network-order addr4.
    // 3. Call connectTargetInterruptible with a 2s budget.
    // 4. Assert reachable probe succeeds and returns active connection promptly.
    const io = testing.io;

    signals.setInterrupted(false);
    defer signals.setInterrupted(false);

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    var client = std.http.Client{ .allocator = testing.allocator, .io = io };
    defer client.deinit();

    const host_str = "127.0.0.1";
    var target = http_request.ConnectTarget{
        .ip_str = undefined,
        .ip_len = host_str.len,
        .addr4 = .{ 127, 0, 0, 1 },
        .port = port,
        .protocol = .plain,
        .host_name = .{ .bytes = host_str },
    };
    @memcpy(target.ip_str[0..target.ip_len], host_str);

    const started = mini.utils.milliTimestamp();
    const conn = try http_request.connectTargetInterruptible(&client, target, 2_000);
    const elapsed_ms = mini.utils.milliTimestamp() - started;

    try testing.expect(conn != null);
    if (conn) |c| {
        c.closing = true;
        client.connection_pool.release(c, io);
    }
    try testing.expect(elapsed_ms < 1_000);
}


// ---------------------------------------------------------------------------
// Issue #26: literal-IP endpoints must get the bounded probe too.
//
// `resolveConnectTarget()` used to `return null` as soon as the host parsed as
// an IPv4/IPv6 literal — "std will handle it". That made the *most common*
// hanging shape (LAN/proxy endpoints configured as a numeric IP, e.g.
// `MINI_LLM_URL=http://10.255.255.1:8080/v1`) skip the bounded probe entirely,
// so the kernel's full SYN-retry window applied and Ctrl+C was unobserved.
// ---------------------------------------------------------------------------

test "issue26: literal-IPv4 URL gets the bounded probe (interrupt is honoured)" {
    const io = testing.io;

    signals.setInterrupted(false);
    defer signals.setInterrupted(false);

    const interrupter = try std.Thread.spawn(.{}, struct {
        fn run() void {
            std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(200), .awake) catch {};
            signals.setInterrupted(true);
        }
    }.run, .{});
    defer interrupter.join();

    // `preconnectIpv4Interruptible` warms the TLS state (CA bundle), so the
    // client owns allocations and must be deinit'd. Safe here: the interrupt
    // path never returns a connection to release.
    var client = std.http.Client{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    const uri = try std.Uri.parse("http://192.0.2.1:9/");

    const started = mini.utils.milliTimestamp();
    const result = http_request.preconnectIpv4Interruptible(&client, uri);
    const elapsed_ms = mini.utils.milliTimestamp() - started;

    // Before the fix this hung for the kernel retry window (~127s) and returned
    // a connection (probe skipped -> plain blocking connect).
    try testing.expectError(error.Interrupted, result);
    try testing.expect(elapsed_ms < 5_000);
}

test "issue26: literal-IPv4 URL honours the connect budget, not the kernel retry window" {
    const io = testing.io;

    signals.setInterrupted(false);
    defer signals.setInterrupted(false);

    var client = std.http.Client{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    const uri = try std.Uri.parse("http://192.0.2.1:9/");

    const started = mini.utils.milliTimestamp();
    const result = http_request.preconnectIpv4InterruptibleBudget(&client, uri, 1_000);
    const elapsed_ms = mini.utils.milliTimestamp() - started;

    try testing.expectError(error.ConnectTimeout, result);
    try testing.expect(elapsed_ms < 5_000);
}

test "issue26: resolveConnectTarget builds a target for a literal-IPv4 host" {
    // Direct unit coverage for the branch that used to `return null`.
    const io = testing.io;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const uri = try std.Uri.parse("http://10.255.255.1:8080/v1");

    const target = http_request.resolveConnectTarget(io, uri, &host_buf) orelse
        return error.TestUnexpectedResult;

    // Literal bytes must survive verbatim (no DNS round-trip involved).
    try testing.expectEqualStrings("10.255.255.1", target.ip_buf_slice());
    try testing.expectEqual([4]u8{ 10, 255, 255, 1 }, target.addr4);
    try testing.expectEqual(@as(u16, 8080), target.port);
    try testing.expectEqual(std.http.Client.Protocol.plain, target.protocol);
}

test "issue26: resolveConnectTarget still bails out for IPv6 literals" {
    // IPv6 cannot use the IPv4 reachability probe, so falling back to std is
    // correct there — this pins that the fix did not accidentally widen.
    const io = testing.io;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const uri = try std.Uri.parse("http://[2001:db8::1]:8080/");

    try testing.expect(http_request.resolveConnectTarget(io, uri, &host_buf) == null);
}

test "issue26: loopback is exempt from the probe (no phantom connection)" {
    // A loopback connect cannot blackhole: the kernel answers locally, so a dead
    // port fails instantly and a live one completes instantly. Probing anyway
    // opened a throwaway TCP connection to every 127.0.0.1:port endpoint — which
    // is exactly the deployment's LLM proxy shape, and it broke the one-shot
    // integration servers in this file's sibling tests.
    const io = testing.io;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;

    for ([_][]const u8{
        "http://127.0.0.1:8080/v1",
        "http://127.1.2.3:9/",
        "http://localhost:1234/",
    }) |url| {
        const uri = try std.Uri.parse(url);
        try testing.expect(http_request.resolveConnectTarget(io, uri, &host_buf) == null);
    }
}

test "issue26: a routable literal is NOT exempt" {
    // Pins that the exemption is loopback-only, not "all literals".
    const io = testing.io;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const uri = try std.Uri.parse("http://10.255.255.1:8080/v1");

    try testing.expect(http_request.resolveConnectTarget(io, uri, &host_buf) != null);
}
