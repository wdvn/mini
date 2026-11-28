//! rules.zig — Command rules for the bash tool's safety blocklist.
//!
//! The blocklist must answer one question: *does this script actually run a
//! destructive command?* Matching the raw script text answers a different,
//! wrong question — "does the text contain these characters" — and that is how
//! `rm -rf /tmp/scratch` and `grep "pub fn shutdown" src/mcp.zig` came to be
//! blocked. Both are ordinary work; rejecting them costs the agent a whole act
//! and teaches it nothing.
//!
//! So every rule here inspects *command position*: the script is split into
//! shell segments (`;`, `&`, `|`, newline, quote-aware), each segment is
//! reduced to the program that actually runs, and only then is the rule
//! applied. Text in comments, string arguments, and heredoc bodies is inert.

const std = @import("std");

/// Paths where a recursive delete is unrecoverable. Matched as whole words.
const ROOT_PATHS = [_][]const u8{
    "/",     "/*",     "~",     "~/",   "~/*",
    "$HOME", "$HOME/", "${HOME}", "${HOME}/*",
};

/// Thin wrappers that execute their arguments as a command.
const WRAPPERS = [_][]const u8{
    "sudo", "nohup", "exec", "command", "time", "env", "setsid",
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn trimSpace(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

/// True when `s` starts with `word` followed by a word boundary.
/// `shutdown -h now` matches; `shutdown_helper` and `shutdown()` in prose do not.
fn startsWithWord(s: []const u8, word: []const u8) bool {
    if (!std.mem.startsWith(u8, s, word)) return false;
    if (s.len == word.len) return true;
    const next = s[word.len];
    return isSpace(next) or next == ';' or next == '|' or next == '&' or
        next == ')' or next == '(' or next == '!';
}

/// Consume one whitespace-delimited token, returning it and the remainder.
/// Leading whitespace is skipped, so `takeToken(" 0")` yields `"0"`.
fn takeToken(raw: []const u8) struct { token: []const u8, rest: []const u8 } {
    const s = trimSpace(raw);
    var i: usize = 0;
    while (i < s.len and !isSpace(s[i])) : (i += 1) {}
    return .{ .token = s[0..i], .rest = trimSpace(s[i..]) };
}

/// An identifier suitable for `NAME=value`: letters, digits, underscore.
fn isIdent(s: []const u8) bool {
    if (s.len == 0) return false;
    if (std.ascii.isDigit(s[0])) return false;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_') continue;
        return false;
    }
    return true;
}

fn isRootPath(raw: []const u8) bool {
    const t = std.mem.trim(u8, raw, "\"'");
    if (t.len == 0) return false;
    for (ROOT_PATHS) |p| {
        if (std.mem.eql(u8, t, p)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Segment splitting
// ---------------------------------------------------------------------------

/// Splits a script on unquoted shell control operators so each returned slice
/// is one simple command. Quoted text is never split (a `;` inside a string
/// argument is data, not a separator).
const SegmentIter = struct {
    rest: []const u8,

    fn next(self: *SegmentIter) ?[]const u8 {
        if (self.rest.len == 0) return null;
        var i: usize = 0;
        var quote: u8 = 0;
        while (i < self.rest.len) : (i += 1) {
            const c = self.rest[i];
            if (quote != 0) {
                if (c == '\\' and quote == '"') {
                    i += 1; // skip the escaped byte
                    continue;
                }
                if (c == quote) quote = 0;
                continue;
            }
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == '\'' or c == '"') {
                quote = c;
                continue;
            }
            if (c == ';' or c == '\n' or c == '&' or c == '|') break;
        }
        const seg = self.rest[0..@min(i, self.rest.len)];
        self.rest = if (i + 1 < self.rest.len) self.rest[i + 1 ..] else "";
        return seg;
    }
};

/// Drops comments, `sudo`/`nohup`-style wrappers, their flags, and leading
/// `VAR=value` assignments, leaving the program that will actually run.
fn stripToProgram(segment: []const u8) []const u8 {
    var s = trimSpace(segment);
    while (s.len > 0) {
        if (s[0] == '#') return ""; // whole segment is a comment

        // Leading VAR=value assignment(s).
        if (std.mem.indexOfScalar(u8, s, '=')) |eq| {
            const name = s[0..eq];
            if (isIdent(name) and std.mem.indexOfScalar(u8, name, '/') == null) {
                const tok = takeToken(s);
                s = tok.rest;
                continue;
            }
        }

        // Wrapper programs, plus their own leading flags.
        var unwrapped = false;
        for (WRAPPERS) |w| {
            if (!startsWithWord(s, w)) continue;
            s = trimSpace(s[w.len..]);
            while (s.len > 0 and s[0] == '-') {
                const tok = takeToken(s);
                s = tok.rest;
            }
            unwrapped = true;
            break;
        }
        if (!unwrapped) return s;
    }
    return s;
}

// ---------------------------------------------------------------------------
// Individual rules
// ---------------------------------------------------------------------------

/// `rm` whose target is a root path — regardless of flag spelling, because a
/// recursive delete of `/` is unrecoverable either way.
fn checkRm(s: []const u8) ?[]const u8 {
    if (!startsWithWord(s, "rm")) return null;
    var rest = trimSpace(s[2..]);
    while (rest.len > 0 and rest[0] == '-') {
        rest = takeToken(rest).rest;
    }
    var it = std.mem.tokenizeAny(u8, rest, " \t\r\n");
    while (it.next()) |target| {
        if (isRootPath(target)) return "rm -rf /";
    }
    return null;
}

/// True when `arg` is the short flag `c`, either alone (`-f`) or inside a
/// bundle of boolean flags (`-fd`, `-uf`). Long flags are compared exactly, so
/// `--force-with-lease` never matches `--force`.
fn hasShortFlag(arg: []const u8, c: u8) bool {
    if (arg.len < 2 or arg[0] != '-') return false;
    if (arg[1] == '-') return false; // long flag: not a cluster
    return std.mem.indexOfScalar(u8, arg[1..], c) != null;
}

/// `git <sub> <destructive flag>` — the flag must be an argument of that exact
/// subcommand. `--force-with-lease` is deliberate and therefore allowed.
fn checkGit(s: []const u8) ?[]const u8 {
    if (!startsWithWord(s, "git")) return null;
    var rest = trimSpace(s[3..]);
    // Global options before the subcommand (-C dir, --no-pager, ...).
    while (rest.len > 0 and rest[0] == '-') {
        const tok = takeToken(rest);
        rest = tok.rest;
        // `-C dir` / `-c k=v` take a value.
        if ((std.mem.eql(u8, tok.token, "-C") or std.mem.eql(u8, tok.token, "-c")) and rest.len > 0) {
            rest = takeToken(rest).rest;
        }
    }
    if (rest.len == 0) return null;
    const sub_tok = takeToken(rest);
    const sub = sub_tok.token;
    const args = sub_tok.rest;

    var it = std.mem.tokenizeAny(u8, args, " \t\r\n");
    if (std.mem.eql(u8, sub, "push")) {
        while (it.next()) |a| {
            if (hasShortFlag(a, 'f') or std.mem.eql(u8, a, "--force")) return "git push --force";
        }
        return null;
    }
    if (std.mem.eql(u8, sub, "reset")) {
        while (it.next()) |a| {
            if (std.mem.eql(u8, a, "--hard")) return "git reset --hard";
        }
        return null;
    }
    if (std.mem.eql(u8, sub, "clean")) {
        while (it.next()) |a| {
            if (hasShortFlag(a, 'f') or std.mem.eql(u8, a, "--force")) return "git clean -f";
        }
        return null;
    }
    return null;
}

fn checkProgram(s: []const u8) ?[]const u8 {
    if (startsWithWord(s, "shutdown")) return "shutdown";
    if (startsWithWord(s, "reboot")) return "reboot";
    if (startsWithWord(s, "poweroff")) return "poweroff";
    if (startsWithWord(s, "halt")) return "halt";
    if (startsWithWord(s, "init")) {
        const tok = takeToken(s[4..]);
        if (std.mem.eql(u8, tok.token, "0") or std.mem.eql(u8, tok.token, "6")) return "init 0";
        return null;
    }
    if (startsWithWord(s, "dd")) {
        var it = std.mem.tokenizeAny(u8, s[2..], " \t\r\n");
        while (it.next()) |a| {
            if (std.mem.startsWith(u8, a, "if=")) return "dd if=";
        }
        return null;
    }
    // Filesystem formatters: `mkfs`, `mkfs.ext4`, `mke2fs`, `wipefs`.
    if (std.mem.startsWith(u8, s, "mkfs") or std.mem.startsWith(u8, s, "wipefs")) return "mkfs";
    return null;
}

/// Returns the label of the rule this segment violates, or null when the
/// segment is safe. Exposed for tests.
pub fn checkSegment(segment: []const u8) ?[]const u8 {
    const program = stripToProgram(segment);
    if (program.len == 0) return null;
    if (checkRm(program)) |hit| return hit;
    if (checkGit(program)) |hit| return hit;
    return checkProgram(program);
}

/// Scans a whole script and returns the first violated rule label.
/// Heredoc bodies are treated like any other text: a line there only trips a
/// rule when it is itself a command, i.e. essentially never.
pub fn firstViolation(script: []const u8) ?[]const u8 {
    var it = SegmentIter{ .rest = script };
    while (it.next()) |segment| {
        if (checkSegment(segment)) |hit| return hit;
    }
    return null;
}

const testing = std.testing;

test "rules: rm with a scratch target is allowed" {
    try testing.expectEqual(@as(?[]const u8, null), firstViolation("rm -rf /tmp/scratch && echo ok"));
    try testing.expectEqual(@as(?[]const u8, null), firstViolation("rm -rf ./zig-out"));
    try testing.expectEqual(@as(?[]const u8, null), firstViolation("rm -f /tmp/a.log"));
}

test "rules: rm against a root path is blocked" {
    try testing.expectEqualStrings("rm -rf /", firstViolation("rm -rf /").?);
    try testing.expectEqualStrings("rm -rf /", firstViolation("rm -rf /*").?);
    try testing.expectEqualStrings("rm -rf /", firstViolation("rm -fr ~").?);
    try testing.expectEqualStrings("rm -rf /", firstViolation("cd /tmp && rm -rf $HOME").?);
    try testing.expectEqualStrings("rm -rf /", firstViolation("sudo rm -rf -- /").?);
}

test "rules: mentioning a dangerous string in prose is not a command" {
    // The exact false positive that used to cost a full act: a python heredoc
    // whose *text* contains the pattern.
    try testing.expectEqual(@as(?[]const u8, null), firstViolation(
        \\cd /tmp && python3 - <<'PY'
        \\print("cleanup: rm -rf / is never run here")
        \\PY
    ));
}

test "rules: shutdown detection needs command position" {
    try testing.expectEqualStrings("shutdown", firstViolation("shutdown -h now").?);
    try testing.expectEqualStrings("shutdown", firstViolation("cd /tmp; shutdown -h now").?);
    try testing.expectEqualStrings("reboot", firstViolation("sudo reboot").?);
    try testing.expectEqualStrings("init 0", firstViolation("init 0").?);
    // Same word as data / comment / grep pattern.
    try testing.expectEqual(@as(?[]const u8, null), firstViolation("grep -n \"pub fn shutdown\" src/mcp.zig"));
    try testing.expectEqual(@as(?[]const u8, null), firstViolation("# Fix shutdown() to skip child wait\nsed -n 1,9p x.zig"));
    try testing.expectEqual(@as(?[]const u8, null), firstViolation("cd repo && git commit -q -F - <<'EOF'\nadd a graceful shutdown path\nEOF"));
}

test "rules: git rules apply to the flag of that subcommand only" {
    try testing.expectEqualStrings("git push --force", firstViolation("git push --force origin main").?);
    try testing.expectEqualStrings("git push --force", firstViolation("git push -f").?);
    try testing.expectEqualStrings("git reset --hard", firstViolation("git checkout main && git reset --hard origin/main").?);
    try testing.expectEqualStrings("git clean -f", firstViolation("git clean -fd").?);
    // Deliberate variants and prose are fine.
    try testing.expectEqual(@as(?[]const u8, null), firstViolation("git push --force-with-lease origin fix/x"));
    try testing.expectEqual(@as(?[]const u8, null), firstViolation("# earlier attempt used git push --force\ncat /tmp/notes"));
    try testing.expectEqual(@as(?[]const u8, null), firstViolation("git log --grep=\"git reset --hard\""));
}

test "rules: wrappers and assignments are unwrapped before the rule runs" {
    try testing.expectEqualStrings("rm -rf /", firstViolation("A=1 B=2 rm -rf ~").?);
    try testing.expectEqualStrings("shutdown", firstViolation("FOO=1 nohup shutdown -h now").?);
    try testing.expectEqual(@as(?[]const u8, null), firstViolation("FOO=1 rm -rf /tmp/scratch"));
}
