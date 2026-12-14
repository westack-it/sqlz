const std = @import("std");
const inputs = @import("sqlz_inputs");
const migrations = @import("sqlz_migrations");
const diagnostics = @import("sqlz_diagnostics");
const ziggy = @import("ziggy");

const io = std.testing.io;
const allocator = std.testing.allocator;

const valid_manifest =
    \\.format_version = 1,
    \\.revision = "a1b2c3d4e5f6",
    \\.description = "create users",
    \\.created_utc = "2026-09-03T12:00:00Z",
    \\.backends = [.sqlite],
    \\.transaction = .{ .sqlite = .always },
;

const SqlFile = struct { name: []const u8, sql: []const u8 };

/// Writes a revision directory `<id>_<suffix>` targeting SQLite with `files`.
fn writeRevision(dir: std.Io.Dir, id: []const u8, suffix: []const u8, files: []const SqlFile) !void {
    var name_buffer: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "{s}_{s}", .{ id, suffix });
    var revision = try dir.createDirPathOpen(io, name, .{});
    defer revision.close(io);
    var manifest_buffer: [512]u8 = undefined;
    const manifest = try std.fmt.bufPrint(&manifest_buffer,
        \\.format_version = 1,
        \\.revision = "{s}",
        \\.description = "{s}",
        \\.created_utc = "2026-09-03T12:00:00Z",
        \\.backends = [.sqlite],
        \\.transaction = .{{ .sqlite = .always }},
    , .{ id, suffix });
    try revision.writeFile(io, .{ .sub_path = "revision.ziggy", .data = manifest });
    for (files) |file| try revision.writeFile(io, .{ .sub_path = file.name, .data = file.sql });
}

fn writeLedger(dir: std.Io.Dir, ids: []const []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writer.writeAll(".format_version = 1,\n.revisions = [\n");
    for (ids) |id| try writer.print("  \"{s}\",\n", .{id});
    try writer.writeAll("],\n");
    try dir.writeFile(io, .{ .sub_path = "history.ziggy", .data = writer.buffered() });
}

fn create(name: []const u8) SqlFile {
    return .{ .name = "common.sql", .sql = name };
}

fn discover(dir: std.Io.Dir) !migrations.Discovery {
    var project_inputs = try inputs.Inputs.init(allocator, io, dir, .{});
    defer project_inputs.deinit();
    return migrations.discover(allocator, &project_inputs, dir);
}

fn discoverDiagnostics(dir: std.Io.Dir, list: *diagnostics.List) !migrations.Discovery {
    var project_inputs = try inputs.Inputs.init(allocator, io, dir, .{});
    defer project_inputs.deinit();
    return migrations.discoverWithDiagnostics(allocator, &project_inputs, dir, list);
}

fn parse(source_text: []const u8) migrations.ManifestError!migrations.LoadedManifest {
    var meta: ziggy.Deserializer.Meta = .init;
    const source = try allocator.dupeSentinel(u8, source_text, 0);
    defer allocator.free(source);
    return migrations.parseManifest(allocator, source, &meta);
}

fn parseLedger(source_text: []const u8) migrations.LedgerError!migrations.LoadedLedger {
    var meta: ziggy.Deserializer.Meta = .init;
    const source = try allocator.dupeSentinel(u8, source_text, 0);
    defer allocator.free(source);
    return migrations.parseLedger(allocator, source, &meta);
}

test "parses and validates a strict revision manifest" {
    var loaded = try parse(valid_manifest);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("a1b2c3d4e5f6", loaded.manifest().revision);
    try std.testing.expectEqual(migrations.TransactionPolicy.always, loaded.manifest().transaction.sqlite.?);
}

test "rejects incomplete or invalid revision policies" {
    const never_sqlite = try std.mem.replaceOwned(u8, allocator, valid_manifest, ".sqlite = .always", ".sqlite = .never");
    defer allocator.free(never_sqlite);
    try std.testing.expectError(error.UnsupportedSqliteTransaction, parse(never_sqlite));

    const duplicate_backend = try std.mem.replaceOwned(u8, allocator, valid_manifest, "[.sqlite]", "[.sqlite, .sqlite]");
    defer allocator.free(duplicate_backend);
    try std.testing.expectError(error.DuplicateBackend, parse(duplicate_backend));
}

test "rejects the removed draft fields parents and reversible" {
    try std.testing.expectError(error.DraftManifestField, parse(".parents = [],\n" ++ valid_manifest));
    try std.testing.expectError(error.DraftManifestField, parse(valid_manifest ++ "\n.reversible = true,"));
    try std.testing.expectError(error.UnknownField, parse(valid_manifest ++ "\n.other = true,"));
}

test "parses a ledger and rejects invalid or duplicate entries" {
    var ledger = try parseLedger(".format_version = 1,\n.revisions = [\"aaaaaaaaaaaa\", \"bbbbbbbbbbbb\"],");
    defer ledger.deinit();
    try std.testing.expectEqual(@as(usize, 2), ledger.value.revisions.len);

    try std.testing.expectError(error.UnsupportedLedgerFormat, parseLedger(".format_version = 2,\n.revisions = [],"));
    try std.testing.expectError(error.InvalidLedgerEntry, parseLedger(".format_version = 1,\n.revisions = [\"bad\"],"));
    try std.testing.expectError(
        error.DuplicateLedgerEntry,
        parseLedger(".format_version = 1,\n.revisions = [\"aaaaaaaaaaaa\", \"aaaaaaaaaaaa\"],"),
    );
}

test "discovers revisions in ledger order, not directory order" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeRevision(tmp.dir, "bbbbbbbbbbbb", "users", &.{create("CREATE TABLE users (id BIGINT PRIMARY KEY)")});
    try writeRevision(tmp.dir, "aaaaaaaaaaaa", "email", &.{
        .{ .name = "sqlite.sql", .sql = "ALTER TABLE users ADD COLUMN email TEXT" },
    });
    try writeLedger(tmp.dir, &.{ "bbbbbbbbbbbb", "aaaaaaaaaaaa" });

    var discovery = try discover(tmp.dir);
    defer discovery.deinit();
    try std.testing.expectEqual(@as(usize, 2), discovery.revisions.len);
    try std.testing.expectEqualStrings("bbbbbbbbbbbb", discovery.revisions[0].id());
    try std.testing.expectEqualStrings("aaaaaaaaaaaa", discovery.head().?.id());
    try std.testing.expectEqualStrings("ALTER TABLE users ADD COLUMN email TEXT", discovery.revisions[1].backendSql(.sqlite));
}

test "discovers common and backend SQL files" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var revision = try tmp.dir.createDirPathOpen(io, "aaaaaaaaaaaa_create_users", .{});
    defer revision.close(io);
    try revision.writeFile(io, .{
        .sub_path = "revision.ziggy",
        .data =
        \\.format_version = 1,
        \\.revision = "aaaaaaaaaaaa",
        \\.description = "create users",
        \\.created_utc = "2026-09-03T12:00:00Z",
        \\.backends = [.sqlite, .postgres],
        \\.transaction = .{ .sqlite = .always, .postgres = .always },
        ,
    });
    const files = [_]SqlFile{
        .{ .name = "common.sql", .sql = "CREATE TABLE users (id BIGINT PRIMARY KEY)" },
        .{ .name = "sqlite.sql", .sql = "CREATE INDEX sqlite_users ON users(id)" },
        .{ .name = "postgres.sql", .sql = "CREATE INDEX postgres_users ON users(id)" },
    };
    for (files) |file| try revision.writeFile(io, .{ .sub_path = file.name, .data = file.sql });
    try writeLedger(tmp.dir, &.{"aaaaaaaaaaaa"});

    var discovery = try discover(tmp.dir);
    defer discovery.deinit();
    const found = &discovery.revisions[0];
    try std.testing.expectEqualStrings(files[0].sql, found.common_sql);
    try std.testing.expectEqualStrings(files[1].sql, found.backendSql(.sqlite));
    try std.testing.expectEqualStrings(files[2].sql, found.backendSql(.postgres));
}

test "rejects draft up and down SQL files" {
    for ([_][]const u8{ "common.up.sql", "sqlite.down.sql" }) |name| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try writeRevision(tmp.dir, "aaaaaaaaaaaa", "users", &.{
            create("CREATE TABLE users (id BIGINT PRIMARY KEY)"),
            .{ .name = name, .sql = "DROP TABLE users" },
        });
        try writeLedger(tmp.dir, &.{"aaaaaaaaaaaa"});
        try std.testing.expectError(error.DraftSqlFile, discover(tmp.dir));
    }
}

test "rejects a revision without SQL and SQL for an untargeted backend" {
    var empty = std.testing.tmpDir(.{ .iterate = true });
    defer empty.cleanup();
    try writeRevision(empty.dir, "aaaaaaaaaaaa", "empty", &.{});
    try writeLedger(empty.dir, &.{"aaaaaaaaaaaa"});
    try std.testing.expectError(error.MissingUpgradeSql, discover(empty.dir));

    var untargeted = std.testing.tmpDir(.{ .iterate = true });
    defer untargeted.cleanup();
    try writeRevision(untargeted.dir, "aaaaaaaaaaaa", "users", &.{
        create("CREATE TABLE users (id BIGINT PRIMARY KEY)"),
        .{ .name = "postgres.sql", .sql = "CREATE INDEX users_id_key ON users(id)" },
    });
    try writeLedger(untargeted.dir, &.{"aaaaaaaaaaaa"});
    try std.testing.expectError(error.UnexpectedBackendSql, discover(untargeted.dir));
}

test "ledger and directories must agree" {
    var missing = std.testing.tmpDir(.{ .iterate = true });
    defer missing.cleanup();
    try writeRevision(missing.dir, "aaaaaaaaaaaa", "users", &.{create("CREATE TABLE users (id BIGINT)")});
    try std.testing.expectError(error.MissingLedger, discover(missing.dir));

    try writeLedger(missing.dir, &.{ "aaaaaaaaaaaa", "bbbbbbbbbbbb" });
    try std.testing.expectError(error.LedgerEntryWithoutRevision, discover(missing.dir));

    try writeRevision(missing.dir, "bbbbbbbbbbbb", "posts", &.{create("CREATE TABLE posts (id BIGINT)")});
    try writeRevision(missing.dir, "cccccccccccc", "tags", &.{create("CREATE TABLE tags (id BIGINT)")});
    try std.testing.expectError(error.UnlistedRevision, discover(missing.dir));

    var empty = std.testing.tmpDir(.{ .iterate = true });
    defer empty.cleanup();
    try writeLedger(empty.dir, &.{});
    try std.testing.expectError(error.EmptyLedger, discover(empty.dir));
}

test "rejects two directories with the same revision ID" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeRevision(tmp.dir, "aaaaaaaaaaaa", "users", &.{create("CREATE TABLE users (id BIGINT)")});
    try writeRevision(tmp.dir, "aaaaaaaaaaaa", "copy", &.{create("CREATE TABLE copy (id BIGINT)")});
    try writeLedger(tmp.dir, &.{"aaaaaaaaaaaa"});
    try std.testing.expectError(error.DuplicateRevision, discover(tmp.dir));
}

test "migration diagnostics accumulate invalid manifests in path order" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var first = try tmp.dir.createDirPathOpen(io, "aaaaaaaaaaaa_first", .{});
    defer first.close(io);
    try first.writeFile(io, .{
        .sub_path = "revision.ziggy",
        .data =
        \\.format_version = 1,
        \\.revision = "bad",
        \\.description = "first",
        \\.created_utc = "2026-09-03T12:00:00Z",
        \\.backends = [.sqlite],
        \\.transaction = .{ .sqlite = .always },
        ,
    });
    var second = try tmp.dir.createDirPathOpen(io, "bbbbbbbbbbbb_second", .{});
    defer second.close(io);
    try second.writeFile(io, .{
        .sub_path = "revision.ziggy",
        .data =
        \\.format_version = 1,
        \\.revision = "bbbbbbbbbbbb",
        \\.parents = [],
        \\.description = "second",
        \\.created_utc = "2026-09-03T12:00:00Z",
        \\.backends = [.sqlite],
        \\.transaction = .{ .sqlite = .always },
        ,
    });
    try writeLedger(tmp.dir, &.{ "aaaaaaaaaaaa", "bbbbbbbbbbbb" });

    var list: diagnostics.List = .init(allocator, 10);
    defer list.deinit();
    var discovery = try discoverDiagnostics(tmp.dir, &list);
    defer discovery.deinit();
    try std.testing.expectEqual(@as(usize, 0), discovery.revisions.len);
    // Ledger matching is skipped while revisions fail to load, so no M038 follows.
    try std.testing.expectEqual(@as(usize, 2), list.slice().len);
    try std.testing.expectEqualStrings("M002", list.slice()[0].code);
    try std.testing.expectEqualStrings("aaaaaaaaaaaa_first/revision.ziggy", list.slice()[0].primary.?.path);
    try std.testing.expectEqual(@as(usize, 2), list.slice()[0].primary.?.start.line);
    try std.testing.expectEqualStrings("M011", list.slice()[1].code);
    try std.testing.expectEqual(@as(usize, 3), list.slice()[1].primary.?.start.line);
}

test "ledger diagnostics label missing and unlisted revisions" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeRevision(tmp.dir, "aaaaaaaaaaaa", "users", &.{create("CREATE TABLE users (id BIGINT)")});
    try writeRevision(tmp.dir, "cccccccccccc", "tags", &.{create("CREATE TABLE tags (id BIGINT)")});
    try writeLedger(tmp.dir, &.{ "aaaaaaaaaaaa", "bbbbbbbbbbbb" });

    var list: diagnostics.List = .init(allocator, 10);
    defer list.deinit();
    var discovery = try discoverDiagnostics(tmp.dir, &list);
    defer discovery.deinit();
    try std.testing.expectEqual(@as(usize, 2), list.slice().len);
    const missing = list.slice()[0];
    try std.testing.expectEqualStrings("M038", missing.code);
    try std.testing.expectEqualStrings("history.ziggy", missing.primary.?.path);
    try std.testing.expectEqual(@as(usize, 4), missing.primary.?.start.line);
    const unlisted = list.slice()[1];
    try std.testing.expectEqualStrings("M039", unlisted.code);
    try std.testing.expectEqualStrings("cccccccccccc_tags/revision.ziggy", unlisted.primary.?.path);
    try std.testing.expectEqual(@as(usize, 2), unlisted.labels.len);
}

test "a missing or invalid ledger is a diagnostic" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeRevision(tmp.dir, "aaaaaaaaaaaa", "users", &.{create("CREATE TABLE users (id BIGINT)")});

    var list: diagnostics.List = .init(allocator, 10);
    defer list.deinit();
    var missing = try discoverDiagnostics(tmp.dir, &list);
    missing.deinit();
    try std.testing.expectEqualStrings("M035", list.slice()[0].code);

    try tmp.dir.writeFile(io, .{
        .sub_path = "history.ziggy",
        .data = ".format_version = 1,\n.revisions = [\"aaaaaaaaaaaa\", \"aaaaaaaaaaaa\"],\n",
    });
    var duplicate_list: diagnostics.List = .init(allocator, 10);
    defer duplicate_list.deinit();
    var duplicate = try discoverDiagnostics(tmp.dir, &duplicate_list);
    duplicate.deinit();
    try std.testing.expectEqualStrings("M037", duplicate_list.slice()[0].code);
    try std.testing.expectEqualStrings("history.ziggy", duplicate_list.slice()[0].primary.?.path);
}

test "a manifest may start with a byte order mark" {
    var meta: ziggy.Deserializer.Meta = .init;
    const source = try allocator.dupeSentinel(u8, "\xEF\xBB\xBF" ++ valid_manifest, 0);
    defer allocator.free(source);
    var loaded = try migrations.parseManifest(allocator, source, &meta);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("a1b2c3d4e5f6", loaded.manifest().revision);
    // The original bytes are kept for spans and checksums.
    try std.testing.expectEqualStrings(source, loaded.source);
}

test "migration SQL sent to a database drops only the byte order mark" {
    try std.testing.expectEqualStrings("CREATE TABLE t (id INTEGER)", migrations.DiscoveredRevision.executable("\xEF\xBB\xBFCREATE TABLE t (id INTEGER)"));
    try std.testing.expectEqualStrings("DROP TABLE t", migrations.DiscoveredRevision.executable("DROP TABLE t"));
}

/// Manifest and ledger parsing on any bytes either loads or fails with an
/// error; neither crashes nor leaks.
fn checkParseProperties(bytes: []const u8) !void {
    const source = try allocator.dupeSentinel(u8, bytes, 0);
    defer allocator.free(source);
    var meta: ziggy.Deserializer.Meta = .init;
    if (migrations.parseManifest(allocator, source, &meta)) |loaded| {
        var owned = loaded;
        owned.deinit();
    } else |_| {}
    meta = .init;
    if (migrations.parseLedger(allocator, source, &meta)) |loaded| {
        var owned = loaded;
        owned.deinit();
    } else |_| {}
}

test "a manifest string that stops inside a multi-byte sequence is invalid UTF-8" {
    try std.testing.expectError(error.InvalidUtf8, parse(".description = \"\xE2"));
}

const parse_corpus = [_][]const u8{
    valid_manifest,
    "\xEF\xBB\xBF" ++ valid_manifest,
    ".format_version = 1, .revision = \"x\"",
    ".parents = [\"a\", \"a\"],",
    ".transaction = .{ .sqlite = .never }",
    ".format_version = 1,\n.revisions = [\"aaaaaaaaaaaa\", \"bbbbbbbbbbbb\"],",
};

test "parse properties hold for the seed corpus and mutations" {
    for (parse_corpus) |source| try checkParseProperties(source);
    var prng: std.Random.DefaultPrng = .init(0x3a71f357);
    const random = prng.random();
    var buffer: [512]u8 = undefined;
    for (0..1_000) |_| {
        const seed = parse_corpus[random.uintLessThan(usize, parse_corpus.len)];
        @memcpy(buffer[0..seed.len], seed);
        for (0..random.uintLessThan(usize, 6)) |_| {
            buffer[random.uintLessThan(usize, seed.len)] = random.int(u8);
        }
        try checkParseProperties(buffer[0..seed.len]);
    }
}

fn fuzzParse(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [1024]u8 = undefined;
    const length = smith.slice(&buffer);
    try checkParseProperties(buffer[0..length]);
}

test "fuzz revision manifests and ledgers" {
    try std.testing.fuzz({}, fuzzParse, .{ .corpus = &parse_corpus });
}

const plan = migrations.plan;

const plan_ledger = [_]plan.LedgerRevision{
    .{ .id = "aaaaaaaaaaaa", .checksum = "1" },
    .{ .id = "abbbbbbbbbbb", .checksum = "2" },
    .{ .id = "cccccccccccc", .checksum = "3" },
};

fn applied(count: u32) []const plan.AppliedRevision {
    const rows = comptime blk: {
        var result: [plan_ledger.len]plan.AppliedRevision = undefined;
        for (plan_ledger, 0..) |entry, index| result[index] = .{
            .position = index,
            .id = entry.id,
            .checksum = entry.checksum,
        };
        break :blk result;
    };
    return rows[0..count];
}

test "parses upgrade targets" {
    try std.testing.expectEqual(plan.Target.head, try plan.parseTarget("head"));
    try std.testing.expectEqual(@as(u32, 2), (try plan.parseTarget("+2")).relative);
    try std.testing.expectEqualStrings("abc", (try plan.parseTarget("abc")).revision);
    for ([_][]const u8{ "", "+0", "+", "-1", "base", "heads", "ABC", "aaaaaaaaaaaaa", "+x" }) |text| {
        try std.testing.expectError(error.InvalidTarget, plan.parseTarget(text));
    }
}

test "applied state must be a ledger prefix" {
    for (0..plan_ledger.len + 1) |count| {
        try std.testing.expectEqual(plan.State{ .prefix = @intCast(count) }, plan.appliedState(&plan_ledger, applied(@intCast(count))));
    }
    const cases = [_]struct { rows: []const plan.AppliedRevision, kind: plan.DivergenceKind, position: u32 }{
        .{ .rows = &.{.{ .position = 1, .id = "abbbbbbbbbbb", .checksum = "2" }}, .kind = .gap, .position = 0 },
        .{ .rows = &.{.{ .position = 0, .id = "dddddddddddd", .checksum = "1" }}, .kind = .unknown_revision, .position = 0 },
        .{ .rows = &.{.{ .position = 0, .id = "cccccccccccc", .checksum = "3" }}, .kind = .reordered_revision, .position = 0 },
        .{
            .rows = &.{ .{ .position = 0, .id = "aaaaaaaaaaaa", .checksum = "1" }, .{ .position = 1, .id = "abbbbbbbbbbb", .checksum = "x" } },
            .kind = .checksum_mismatch,
            .position = 1,
        },
    };
    for (cases) |case| {
        const divergence = plan.appliedState(&plan_ledger, case.rows).diverged;
        try std.testing.expectEqual(case.kind, divergence.kind);
        try std.testing.expectEqual(case.position, divergence.position);
    }
    const beyond = [_]plan.AppliedRevision{
        .{ .position = 0, .id = "aaaaaaaaaaaa", .checksum = "1" },
        .{ .position = 1, .id = "abbbbbbbbbbb", .checksum = "2" },
        .{ .position = 2, .id = "cccccccccccc", .checksum = "3" },
        .{ .position = 3, .id = "dddddddddddd", .checksum = "4" },
    };
    try std.testing.expectEqual(plan.DivergenceKind.unknown_revision, plan.appliedState(&plan_ledger, &beyond).diverged.kind);
}

test "plans forward upgrades for every target form" {
    const Case = struct { applied: u32, target: []const u8, start: u32, end: u32 };
    const cases = [_]Case{
        .{ .applied = 0, .target = "head", .start = 0, .end = 3 },
        .{ .applied = 3, .target = "head", .start = 3, .end = 3 },
        .{ .applied = 1, .target = "+1", .start = 1, .end = 2 },
        .{ .applied = 0, .target = "+3", .start = 0, .end = 3 },
        .{ .applied = 0, .target = "c", .start = 0, .end = 3 },
        .{ .applied = 0, .target = "abbbbbbbbbbb", .start = 0, .end = 2 },
        .{ .applied = 2, .target = "ab", .start = 2, .end = 2 },
    };
    for (cases) |case| {
        const result = try plan.planUpgrade(&plan_ledger, applied(case.applied), try plan.parseTarget(case.target));
        try std.testing.expectEqual(case.start, result.start);
        try std.testing.expectEqual(case.end, result.end);
        try std.testing.expectEqual(@as(usize, case.end - case.start), result.revisions(&plan_ledger).len);
    }
}

test "rejects ambiguous, unknown, behind, and beyond-head targets and diverged state" {
    try std.testing.expectError(error.AmbiguousTarget, plan.planUpgrade(&plan_ledger, applied(0), try plan.parseTarget("a")));
    try std.testing.expectError(error.UnknownTarget, plan.planUpgrade(&plan_ledger, applied(0), try plan.parseTarget("d")));
    try std.testing.expectError(error.TargetBehindPosition, plan.planUpgrade(&plan_ledger, applied(2), try plan.parseTarget("aaaa")));
    try std.testing.expectError(error.TargetBeyondHead, plan.planUpgrade(&plan_ledger, applied(2), try plan.parseTarget("+2")));
    const reordered = [_]plan.AppliedRevision{.{ .position = 0, .id = "cccccccccccc", .checksum = "3" }};
    try std.testing.expectError(error.StateDiverged, plan.planUpgrade(&plan_ledger, &reordered, .head));
}

test "stamp keeps the prefix invariant and moves strictly forward" {
    const stamped = try plan.planStamp(&plan_ledger, applied(1), try plan.parseTarget("cccc"));
    try std.testing.expectEqual(@as(u32, 1), stamped.start);
    try std.testing.expectEqual(@as(u32, 3), stamped.end);
    try std.testing.expectError(error.StampNotForward, plan.planStamp(&plan_ledger, applied(2), try plan.parseTarget("ab")));
    try std.testing.expectError(error.TargetBehindPosition, plan.planStamp(&plan_ledger, applied(2), try plan.parseTarget("aaaa")));
    try std.testing.expectError(error.StampNotForward, plan.planStamp(&plan_ledger, applied(3), .head));
}
