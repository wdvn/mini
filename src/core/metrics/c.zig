//! core/metrics/c.zig — the single `@cImport` site for SQLite.
//!
//! Kept in its own tiny module (`metrics_sql`, see build.zig) because the
//! include path and the static-library linkage live on this module only.
//! Every other module reaches SQLite through `@import("metrics_sql")`, so
//! adding the dependency costs one build.zig import per module instead of a
//! duplicated include path + linkLibrary pair (RFC 002 §3.1).

pub const c = @cImport({
    @cInclude("sqlite3.h");
});
