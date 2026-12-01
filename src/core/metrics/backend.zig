//! core/metrics/backend.zig — which store is authoritative (RFC 002 §4, Phase 3.1).
//!
//! Until Phase 3 the JSONL journal was the only record and `metrics.db` a shadow
//! copy of it. 3.3 kept the journal as a *retained artifact* (decision 21), but
//! the direction of authority still has to become explicit somewhere, because two
//! read paths exist and only one of them can be the answer when they disagree.
//!
//! `MINI_LEDGER_BACKEND` selects it:
//!   - `sqlite` (default) — `metrics.db` answers; a journal is read only for a
//!     session the store does not know (pre-Phase-3 history, no backfill:
//!     decision 11) or whose mirrored stream was evicted.
//!   - `jsonl` — the pre-Phase-3 behaviour, byte for byte: the journal is read
//!     and the store is not opened. Kept so the flip is reversible without a
//!     rebuild, and so "no behavioural diff" is testable rather than asserted.
//!
//! An unrecognised value resolves to `sqlite` instead of failing, matching how
//! every other `MINI_*` knob treats a typo (`journal.resolveMaxJournalSessions`): a
//! mistyped env var must not cost an act.

const std = @import("std");
const utils = @import("../utils.zig");

pub const Backend = enum {
    sqlite,
    jsonl,

    pub fn label(self: Backend) []const u8 {
        return switch (self) {
            .sqlite => "sqlite",
            .jsonl => "jsonl",
        };
    }
};

/// Reads `MINI_LEDGER_BACKEND` once per call. Not cached: the env var is a
/// debugging switch meant to be flipped between runs, and tests set it around
/// the call site they exercise.
pub fn active() Backend {
    const raw = utils.getEnvSlice("MINI_LEDGER_BACKEND") orelse return .sqlite;
    if (std.mem.eql(u8, raw, "jsonl")) return .jsonl;
    return .sqlite;
}

test "backend: defaults to sqlite and maps the env var" {
    const testing = std.testing;
    const setenv = struct {
        extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern fn unsetenv(name: [*:0]const u8) c_int;
    };
    defer _ = setenv.unsetenv("MINI_LEDGER_BACKEND");

    // Unset: the store answers.
    _ = setenv.unsetenv("MINI_LEDGER_BACKEND");
    try testing.expectEqual(Backend.sqlite, active());

    _ = setenv.setenv("MINI_LEDGER_BACKEND", "jsonl", 1);
    try testing.expectEqual(Backend.jsonl, active());

    // A typo must not fail the run; it decays to the default.
    _ = setenv.setenv("MINI_LEDGER_BACKEND", "sqlit3", 1);
    try testing.expectEqual(Backend.sqlite, active());

    // Empty is treated as unset, like every other `utils.getEnvSlice` caller.
    _ = setenv.setenv("MINI_LEDGER_BACKEND", "", 1);
    try testing.expectEqual(Backend.sqlite, active());
}
