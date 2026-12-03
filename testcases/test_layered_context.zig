//! Aggregate runner for the four layered-context modules (proposal §5–§7).
//! Exists so `zig build test-layered` can run just these without the full
//! `test-unit` aggregate (which OOMs on small machines).
const mini = @import("mini");

test {
    _ = mini.history_mod.clearing;
    _ = mini.history_mod.compaction;
    _ = mini.history_mod.microcompact;
    _ = @import("mini").policy_mod;
}
