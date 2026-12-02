//! plan.zig — Structured Planning System
//!
//! Refactored into modular sub-package under `core/plan/`:
//!   - `plan/types.zig`       — StepStatus, PlanPhase, StepVerification, PlanStep, Plan, PlanDrift
//!   - `plan/parser.zig`      — Dual-format JSON/Markdown plan extraction
//!   - `plan/executor.zig`    — Step execution, verification, and lifecycle tracking
//!   - `plan/dispatch.zig`    — Subagent and parallel execution dispatch
//!   - `plan/monitor.zig`     — Drift detection and soft-enforcement
//!   - `plan/store.zig`       — Persistent plan storage & CAS integration
//!   - `plan/integration.zig` — Agent loop integration, PlanState, display rendering
//!
//! This file maintains 100% backward compatibility for all existing imports.

pub const types = @import("plan/types.zig");
pub const parser = @import("plan/parser.zig");
pub const executor = @import("plan/executor.zig");
pub const dispatch = @import("plan/dispatch.zig");
pub const monitor = @import("plan/monitor.zig");
pub const store = @import("plan/store.zig");
pub const integration = @import("plan/integration.zig");

// Re-export core types for ergonomic API (compatible with plan_mod)
pub const StepStatus = types.StepStatus;
pub const parseStepStatus = types.parseStepStatus;
pub const PlanPhase = types.PlanPhase;
pub const parsePlanPhase = types.parsePlanPhase;
pub const VerificationStatus = types.VerificationStatus;
pub const parseVerificationStatus = types.parseVerificationStatus;
pub const VerificationKind = types.VerificationKind;
pub const StepVerification = types.StepVerification;
pub const PlanStep = types.PlanStep;
pub const Plan = types.Plan;
pub const PlanDrift = types.PlanDrift;
pub const validateDAG = types.validateDAG;
pub const checkCycles = types.checkCycles;
