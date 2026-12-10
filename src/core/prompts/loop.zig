//! prompts/loop.zig — Loop-related advisories shared across subsystems.

// ---------------------------------------------------------------------------
// Advisory notes
// ---------------------------------------------------------------------------

/// Strong advisory note appended to loop checkpoints (act now, decision is yours).
pub const advisory_note_strong =
    "⚠️ Advisory Note: these suggestions are heuristics from past workflows, not hard rules — you stay in control of the decision, but staying in the loop has priority over repeating it.";

// ---------------------------------------------------------------------------
// Continuation advisories (injected as user messages)
// ---------------------------------------------------------------------------

/// Empty-response continuation advisory (injected as user message).
pub const empty_response_advisory =
    "[System] Your previous response was empty (whitespace only), which makes no progress. Continue now with EXACTLY ONE of:\n" ++
    "  - a well-formed tool call to execute the required action, or\n" ++
    "  - a substantive Final Answer text for the user.";
