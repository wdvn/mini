//! core/metrics — SQLite-backed metrics store (RFC 002).
//!
//! Layers, bottom-up:
//!   - `c.zig`      — the only `@cImport("sqlite3.h")` site.
//!   - `db.zig`     — connection / statement wrapper.
//!   - `schema.zig` — DDL and forward-only migrations (`PRAGMA user_version`).
//!   - `writer.zig` — domain events → rows; best-effort, never aborts an act.
//!   - `stats.zig`  — cross-session aggregates for `/stats` (Phase 2.1).
//!   - `sessions.zig` — per-session reads for `list`/`detail` (Phase 2.2).
//!
//! The JSONL journal remains the source of truth through Phase 2. In Phase 1
//! this store is a shadow write: every row can be recomputed from the journal,
//! and deleting `metrics.db` costs nothing but history.
const std = @import("std");

pub const db = @import("metrics/db.zig");
pub const schema = @import("metrics/schema.zig");
pub const writer = @import("metrics/writer.zig");
pub const sink = @import("metrics/sink.zig");
pub const stats = @import("metrics/stats.zig");
pub const sessions = @import("metrics/sessions.zig");

test {
    // Zig analyses imported files lazily, so a `pub const sub = @import(...)`
    // that nothing references keeps that file's tests out of the binary.
    // Referencing the namespaces here pulls them in.
    std.testing.refAllDecls(@This());
    _ = @import("metrics/sink.zig");
    _ = @import("metrics/sessions.zig");
}
