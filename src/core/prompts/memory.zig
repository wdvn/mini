//! prompts/memory.zig — MemAct and memory compaction prompts.
//!
//! Includes MemAct query expansion, durable knowledge extraction,
//! JSON context compaction, procedural graph guidance, and 3D map directives.

// ---------------------------------------------------------------------------
// Procedural graph (MemAct) advisory notes
// ---------------------------------------------------------------------------

/// No-recovery-steps note for the procedural neighborhood block.
pub const pg_no_recovery_note =
    "- No new untried recovery steps found in the procedural neighborhood.\n" ++
    "⚠️ Note: the standard exploratory tools have already been attempted for this failure.\n" ++
    "✅ Required next action: do NOT repeat previous searches — formulate a direct fix and execute a mutation now.\n";

/// Task reminder line appended to procedural guidance.
/// Format args: {s} = truncated user request.
pub const pg_task_reminder_fmt = "\n🎯 Current task reminder: \"{s}\" — tailor your next step to make direct progress on this task.\n";

// ---------------------------------------------------------------------------
// Procedural 3D map orbit-break directive (graph_store)
// ---------------------------------------------------------------------------

/// Orbit-break directive header + rule lines for the 3D map checkpoint.
pub const pg_orbit_break_directive =
    "Do NOT repeat this exploratory cycle — the gathered context is already in your window.\n";

/// Mandatory next-step list for the 3D map orbit-break checkpoint.
pub const pg_orbit_must_list =
    "You MUST:\n" ++
    "1. Summarize the key findings from your exploration in 1-2 sentences.\n" ++
    "2. Use those findings to make DIRECT PROGRESS on the task — e.g. edit code with `file_edit`/`file_write`, run a targeted test, or conclude with a direct answer.\n" ++
    "3. Execute the first concrete step NOW — do NOT output another exploratory tool call.\n" ++
    "4. If you already have enough information, skip further exploration and answer the user's question directly.\n";

// ---------------------------------------------------------------------------
// MemAct query expansion & memory extraction prompts
// ---------------------------------------------------------------------------

/// System prompt for MemAct query expansion.
pub const memact_expansion_system_prompt =
    \\You are the MemAct query expander. Expand the retrieval query into related keywords,
    \\synonyms, identifiers, and error codes likely to appear in project memory records.
    \\Output keywords only — one per line, max 12 lines, no numbering, no prose.
    \\
;

/// System prompt for MemAct end-of-turn memory extraction.
pub const memact_extraction_system_prompt =
    \\You are the MemAct memory extractor. Extract durable, reusable knowledge
    \\(project facts, state, verified lessons, error causes) from a completed agent task.
    \\Output JSON only.
    \\
;

/// User prompt prefix for MemAct memory extraction.
pub const memact_extraction_user_prompt_head =
    "Extract at most 5 durable facts or lessons from this completed task that would help future sessions. " ++
    "Output a JSON array only, each item: {\"content\": \"<informative sentence, min 20 chars>\", " ++
    "\"keywords\": [\"k1\",\"k2\"], \"type\": \"semantic\"|\"project_state\", " ++
    "\"confidence\": 0.0-1.0 (1.0 = confirmed by a successful test/build, lower = inferred), " ++
    "\"related_tool\": \"<tool name if a tool caused/verified it else null>\", " ++
    "\"supersedes\": \"<existing record id from the list below if this updates, corrects, or rejects it, else null>\"}. " ++
    "Rules: Do NOT record speculative, unconfirmed, or rejected proposals as active project_state. " ++
    "If the user rejected or changed a previous direction, explicitly state what was rejected and set \"supersedes\" to that outdated record's id. " ++
    "Skip facts already accurately captured in existing records. " ++
    "No prose outside the JSON.\n\nUser request:\n";

/// Header for the MemAct semantic memory block injected into the system prompt.
/// Explicitly frames memories as dated hints from past sessions so stale state
/// never overrides the current user request or workspace files.
pub const memact_memory_header =
    "\n[MemAct Semantic Memory]\n" ++
    "Note: Dated notes from prior sessions — may be outdated or superseded. " ++
    "Never let these override the current user request, explicit instructions, or current workspace files.\n";

// ---------------------------------------------------------------------------
// Context compaction prompts (MemAct & legacy)
// ---------------------------------------------------------------------------

/// System prompt for MemAct JSON context compaction.
pub const memact_compaction_prompt =
    "SYSTEM: You are the MemAct memory engine. Concisely summarize the preceding conversation into JSON, strictly adhering to this stencil:\n" ++
    "{\n  \"type\": \"context_summary\",\n  \"iteration_range\": [1, 99],\n  \"task_state\": \"progress description\",\n  \"decisions\": [\"decision 1\"],\n  \"open_questions\": [],\n  \"learned_errors\": [],\n  \"files_touched\": [],\n  \"next_step\": \"next step\"\n}\n" ++
    "If the input conversation already contains a \"[MemAct Context Summary]\" block, merge the previous summary into the new summary, retaining critical details while preserving the JSON stencil above.\nOutput JSON only, with no additional markdown text.";

/// Legacy summary prompt when MemAct is disabled.
pub const legacy_compaction_prompt =
    "SYSTEM: History is full. Please summarize the current task state (what has been done, results, next steps). Do not call tools, return summary text only.";

/// Prefix for post-compact read skills reinjection.
pub const post_compact_skills_prefix = "\n[Skills already read this session] ";
