//! test_skills_lazy_index.zig — Issue #9: lazy skill attachment.
//!
//! Validates that the system-prompt skill block is a compact index (name + path,
//! no description) and that descriptions are surfaced on demand via the `skills`
//! `operation="search"` path.
//!
//! The skill loader reads `MINI_HOME/skills/<name>/SKILL.md`. We create a tmpDir
//! as MINI_HOME and write two skills under it.

const std = @import("std");
const mini = @import("mini");
const skills_mod = mini.skills_mod;
const registry = mini.tools_mod;

const alloc = std.testing.allocator;

test "issue9: compact index omits description; search returns it" {
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // MINI_HOME must contain a `skills/` subtree.
    try tmp.dir.createDirPath(io, "skills/alpha");
    try tmp.dir.createDirPath(io, "skills/beta");

    try tmp.dir.writeFile(io, .{
        .sub_path = "skills/alpha/SKILL.md",
        .data =
            \\---
            \\name: alpha
            \\description: Use alpha when testing lazy index rendering.
            \\---
            \\# Body
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "skills/beta/SKILL.md",
        .data =
            \\---
            \\name: beta
            \\description: Use beta for database migration tasks.
            \\---
            \\# Body
        ,
    });

    // The loader opens relative to process cwd; point MINI_HOME at the tmpDir's
    // absolute path so `<MINI_HOME>/skills` resolves to what we just wrote.
    const home_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home_path);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("MINI_HOME", home_path);

    const n = skills_mod.loadSkills(alloc, io, &env);
    defer skills_mod.deinitSkills();
    try std.testing.expect(n == 2);

    // 1. Compact index: name + path present, description absent.
    const block = try skills_mod.buildSkillsBlock(alloc);
    defer if (block) |b| alloc.free(b);
    try std.testing.expect(block != null);
    try std.testing.expect(std.mem.indexOf(u8, block.?, "alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, block.?, "beta") != null);
    try std.testing.expect(std.mem.indexOf(u8, block.?, "Use alpha when") == null);
    try std.testing.expect(std.mem.indexOf(u8, block.?, "Use beta for") == null);

    // 2. Search returns description + path for a matching query.
    const res = try registry.executeSkills(alloc, io, "{\"operation\":\"search\",\"query\":\"lazy index\"}");
    defer alloc.free(res);
    try std.testing.expect(std.mem.indexOf(u8, res, "alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "Use alpha when testing lazy index rendering.") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "\"path\"") != null);

    // 3. Empty query = match all (both skills listed).
    const all = try registry.executeSkills(alloc, io, "{\"operation\":\"search\",\"query\":\"\"}");
    defer alloc.free(all);
    try std.testing.expect(std.mem.indexOf(u8, all, "alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "beta") != null);

    // 4. No match -> no_match hint object.
    const none = try registry.executeSkills(alloc, io, "{\"operation\":\"search\",\"query\":\"zzzzz\"}");
    defer alloc.free(none);
    try std.testing.expect(std.mem.indexOf(u8, none, "no_match") != null);
}

test "issue9: compact index stays under byte budget" {
    // Regression guard: 16 skills must render a compact index well under 1 KB
    // (previously each skill's ~235B description was dumped into the static prefix).
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var i: usize = 0;
    while (i < 16) : (i += 1) {
        const dir = try std.fmt.allocPrint(alloc, "skills/s{d}", .{i});
        defer alloc.free(dir);
        try tmp.dir.createDirPath(io, dir);
        const path = try std.fmt.allocPrint(alloc, "skills/s{d}/SKILL.md", .{i});
        defer alloc.free(path);
        const data = try std.fmt.allocPrint(
            alloc,
            "---\nname: s{d}\ndescription: A reasonably long description for skill number {d} used to trigger on many task types and bloat the prompt.\n---\n# Body\n",
            .{ i, i },
        );
        defer alloc.free(data);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    const home_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home_path);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("MINI_HOME", home_path);

    const n = skills_mod.loadSkills(alloc, io, &env);
    defer skills_mod.deinitSkills();
    try std.testing.expect(n == 16);

    const block = try skills_mod.buildSkillsBlock(alloc);
    defer if (block) |b| alloc.free(b);
    try std.testing.expect(block != null);

    // The budget must be path-length independent: an absolute tmpDir path can be
    // 100+ bytes, which would make a fixed byte ceiling fail on deep workspaces
    // while the index is still correct. Assert the real invariant instead:
    //   1. every description is absent (the pre-#9 bug dumped each one),
    //   2. each row is exactly one line and carries only name + path,
    //   3. total size == header + rows, each row < path + 32 bytes of markup.
    const header = @import("mini").prompts_mod.skills_guidance_header;
    try std.testing.expect(std.mem.indexOf(u8, block.?, "A reasonably long description") == null);

    var rows: usize = 0;
    var it = std.mem.splitScalar(u8, block.?, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "- **s")) continue;
        rows += 1;
        const path_start = std.mem.indexOfScalar(u8, line, '`') orelse return error.MalformedRow;
        const path_end = std.mem.lastIndexOfScalar(u8, line, '`') orelse return error.MalformedRow;
        const path_len = path_end - path_start - 1;
        try std.testing.expect(line.len <= path_len + 32);
    }
    try std.testing.expectEqual(@as(usize, 16), rows);
    try std.testing.expect(block.?.len < header.len + 16 * 256);
}