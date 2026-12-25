# Testing Suite, Benchmarks & Verification Guide

## 1. Multi-Tier All-In-One Test Suite

`mini-agent` features an automated, multi-tiered test suite that validates unit logic, security sandboxing, and end-to-end model interactions in a single command.

```
                          ┌────────────────────────────┐
                          │   zig build test           │
                          │   (All-In-One Test Suite)  │
                          └─────────────┬──────────────┘
                                        │
           ┌────────────────────────────┼────────────────────────────┐
           ▼                            ▼                            ▼
┌──────────────────────┐    ┌──────────────────────┐    ┌──────────────────────┐
│  Tier 1: Unit Tests  │    │ Tier 2: Integration  │    │  Tier 3: Mock LLM    │
│  (src/main.zig)      │    │ (testcases/test_*.zig│    │  (scripts/mock_...js)│
├──────────────────────┤    ├──────────────────────┤    ├──────────────────────┤
│ - Core agent loop    │    │ - Per-Act isolation  │    │ - Simple/long stream │
│ - JSON & ANSI parser │    │ - Allow/block policy │    │ - Bash multi-turn    │
│ - CSR Graph engine   │    │ - CAS & SQLite metrics│   │ - Recovery & telemetry
│ - Protocol & types   │    │ - Memory leak audit  │    │ - Vision (@image)    │
└──────────────────────┘    └──────────────────────┘    └──────────────────────┘
```

---

## 2. Test Execution Commands

| Target Command | Description | Node.js Required? |
|---|---|---|
| `zig build test --summary all` | Runs the complete 3-tier suite (unit tests, standalone testcases, and 10 E2E mock LLM tests). Pre-commit standard. | Yes |
| `zig build test-unit` | Runs Tier 1 (Unit) and Tier 2 (Security/VM integration) tests only. Fast local iteration. | No |
| `zig build test -Dskip-e2e=true` | Equivalent to `test-unit`. Skips external server dependencies. | No |
| `zig build test-unit-only -Dunit-filter=<name>` | Runs matching `src/` unit tests only for fast iteration. | No |
| `zig build test-metrics` | Runs SQLite metrics store tests only. | No |
| `zig build test-memact` | Runs MemAct tools, registry, and CodeAct binding tests only. | No |
| `zig build test-layered` | Runs layered context (clearing/micro-compact/compaction/policy) tests only. | No |
| `zig build test-tool-timeout` | Runs per-tool-call timeout tests only. | No |
| `zig build test-e2e` | Runs only Tier 3 E2E mock server tests against compiled `mini` binary. | Yes |
| `zig build test -Dtest-port=8400` | Overrides the default mock server port (8399) in case of port collisions. | Yes |

---

## 3. Test Tier Specifications

### 3.1. Tier 1: Unit Tests
Direct unit tests compiled across all submodules from `src/main.zig`:
- **Core Engine**: Configuration loading, environment resolution, and history management.
- **Protocol**: Message serialization, tool use schemas, and token chunk decoders.
- **Algorithms**: CSR graph compilation, DFS cycle detection, BFS neighborhood traversal, and BM25 ranking.
- **UI**: UTF-8 line editor arithmetic, bracketed paste state machine, and streaming markdown lexer.

### 3.2. Tier 2: Standalone Integration & Security Suites (`testcases/test_*.zig`)
Dedicated test binaries verify system invariants, regression cases, and subsystems (e.g., `test_codeact_security.zig`, `test_codeact_vm_isolation.zig`, `test_tool_call_timeout.zig`, `test_layered_context.zig`, `test_memact_tools.zig`, `test_metrics_*.zig`, `test_protocol_*.zig`, `test_durable_task.zig`, `test_process_parent_death.zig`, `test_clean_exit_leak.zig`):
- **Per-Act VM Isolation**: Verifies that variables declared in Act 1 (`const x = 10;`) do not contaminate Act 2, and that syntax collisions raise clean errors rather than process aborts.
- **Policy Enforcement**: Asserts that tools excluded by `MINI_TOOL_ALLOWLIST` or listed in `MINI_TOOL_BLOCKLIST` fail with a `TypeError` when called via `mini.*` in JavaScript.
- **CAS Rollback & Metrics**: Verifies CAS snapshots, atomic checkpoints, SQLite `metrics.db` dual-write/shadow parity, and protocol serializers.
- **Memory Leak Audit**: Evaluates teardown sequences with `std.heap.Check.ok` to ensure zero memory leaks upon process exit.

### 3.3. Tier 3: End-to-End Mock LLM Suite
Spawns an independent Node.js server (`scripts/mock_llm_server.js`) on port 8399 mimicking OpenAI SSE/JSON endpoints and runs 10 E2E checks (`scripts/run_tests_with_mock.sh`) against the compiled `mini` binary, including simple text, long SSE streaming, multi-turn `bash`, `act_completed` usage telemetry in the journal, recovery regressions, thinking-only nudge advisories, slow-turn alerts, model capability effort clipping, and `@image:<path>` vision ingestion.

---

## 4. Benchmark Suite

`mini-agent` includes a real-world coding benchmark harness in `testcases/` backed by SWE-bench Verified (`django/django`, easy difficulty `<15 min fix`).

### 4.1. SWE-bench Verified — Easy Django 10-Task Subset
Evaluates the agent on 10 real GitHub issues from `django/django` (`<15 min fix` difficulty):
- **Dataset**: `testcases/swebench_verified_subset.json` (10 `django/django` tasks)
- **Fetcher**: `scripts/fetch_swebench_django10.py`
- **Harness**: `testcases/run_swebench_benchmark.sh` (`all`, `1`..`10`, `easy`, or `<instance_id>`) and `testcases/evaluate_swebench.py`
- Measures patch generation validity, target file alignment, similarity against the gold patch, and execution duration.

---

## 5. Release & Cross-Compilation

To build optimized release binaries for distribution:

```bash
# Optimized Linux build
zig build -Doptimize=ReleaseSafe

# Cross-compile for Linux ARM64
zig build -Dtarget=aarch64-linux-gnu -Doptimize=ReleaseSafe

# Multi-platform packaging script
./scripts/build_release.sh
```

Packaged archives are written to `releases/` containing the compiled binary, standard skills library, and setup scripts.
