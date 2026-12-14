//! Migration discovery. Revisions are forward-only and totally ordered by the
//! ledger `history.ziggy` in the migration root (ADR 0044). Each revision
//! directory holds a manifest and upgrade SQL: `common.sql`, then
//! `<backend>.sql`.
const std = @import("std");
const ziggy = @import("ziggy");
const diagnostics = @import("sqlz_diagnostics");
const inputs = @import("sqlz_inputs");
const source_manager = @import("sqlz_source");

pub const Backend = enum { sqlite, postgres };
pub const TransactionPolicy = enum { always, never };

pub const ledger_file = "history.ziggy";

/// Forward-only planning over the ledger.
pub const plan = @import("migration_plan.zig");

/// Manifest fields and files of the superseded revision-DAG draft. They are
/// rejected with a diagnostic that names the replacement.
const draft_fields = [_][]const u8{ "parents", "reversible" };
const draft_sql_files = [_][]const u8{
    "common.up.sql",   "common.down.sql",
    "sqlite.up.sql",   "sqlite.down.sql",
    "postgres.up.sql", "postgres.down.sql",
};

pub const Transactions = struct {
    sqlite: ?TransactionPolicy = null,
    postgres: ?TransactionPolicy = null,
};

pub const Manifest = struct {
    format_version: u32,
    revision: []const u8,
    description: []const u8,
    created_utc: []const u8,
    backends: []const Backend,
    transaction: Transactions,
};

pub const Ledger = struct {
    format_version: u32,
    revisions: []const []const u8,
};

pub const ManifestValidationError = error{
    UnsupportedFormatVersion,
    InvalidRevisionId,
    EmptyDescription,
    InvalidCreatedUtc,
    MissingBackend,
    DuplicateBackend,
    MissingTransactionPolicy,
    UnexpectedTransactionPolicy,
    UnsupportedSqliteTransaction,
    DraftManifestField,
    InvalidUtf8,
};

pub const ManifestError = ziggy.Deserializer.Error || ManifestValidationError;

pub const LedgerValidationError = error{
    UnsupportedLedgerFormat,
    InvalidLedgerEntry,
    DuplicateLedgerEntry,
    InvalidUtf8,
};

pub const LedgerError = ziggy.Deserializer.Error || LedgerValidationError;

pub const LoadedManifest = struct {
    value: Manifest,
    source: []const u8,
    arena: std.heap.ArenaAllocator,

    pub fn manifest(self: *const LoadedManifest) *const Manifest {
        return &self.value;
    }

    pub fn deinit(self: *LoadedManifest) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const LoadedLedger = struct {
    value: Ledger,
    source: []const u8,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *LoadedLedger) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const DiscoveredRevision = struct {
    allocator: std.mem.Allocator,
    directory: []const u8,
    manifest_path: []const u8,
    manifest: LoadedManifest,
    common_sql: []const u8,
    sqlite_sql: []const u8,
    postgres_sql: []const u8,

    /// Migration SQL as a database receives it. The file's original bytes,
    /// byte order mark included, stay in the revision for checksums.
    pub fn executable(sql: []const u8) []const u8 {
        return source_manager.withoutBom(sql);
    }

    pub fn id(self: *const DiscoveredRevision) []const u8 {
        return self.manifest.manifest().revision;
    }

    pub fn backendSql(self: *const DiscoveredRevision, backend: Backend) []const u8 {
        return switch (backend) {
            .sqlite => self.sqlite_sql,
            .postgres => self.postgres_sql,
        };
    }

    pub fn deinit(self: *DiscoveredRevision) void {
        self.manifest.deinit();
        self.allocator.free(self.directory);
        self.allocator.free(self.manifest_path);
        self.allocator.free(self.common_sql);
        self.allocator.free(self.sqlite_sql);
        self.allocator.free(self.postgres_sql);
        self.* = undefined;
    }
};

pub const Discovery = struct {
    allocator: std.mem.Allocator,
    /// Revisions in ledger order; the last one is the head.
    revisions: []DiscoveredRevision,

    pub fn head(self: *const Discovery) ?*const DiscoveredRevision {
        if (self.revisions.len == 0) return null;
        return &self.revisions[self.revisions.len - 1];
    }

    pub fn deinit(self: *Discovery) void {
        for (self.revisions) |*revision| revision.deinit();
        self.allocator.free(self.revisions);
        self.* = undefined;
    }
};

pub const DiscoveryError = error{
    DirectoryRevisionMismatch,
    MissingUpgradeSql,
    DraftSqlFile,
    UnexpectedBackendSql,
    DuplicateRevision,
    MissingLedger,
    EmptyLedger,
    LedgerEntryWithoutRevision,
    UnlistedRevision,
};

pub fn parseManifest(
    allocator: std.mem.Allocator,
    source: [:0]const u8,
    meta: *ziggy.Deserializer.Meta,
) ManifestError!LoadedManifest {
    // Ziggy's tokenizer reads past the end of a string that stops inside a
    // multi-byte sequence, so it only ever sees valid UTF-8.
    if (source_manager.invalidUtf8Offset(source) != null) return error.InvalidUtf8;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const masked = try maskBom(arena.allocator(), source);
    const value = ziggy.deserializeLeaky(Manifest, arena.allocator(), masked, meta, .{
        .copy_strings = .always,
    }) catch |err| {
        if (err == error.UnknownField and isDraftField(meta.error_loc.slice(masked)))
            return error.DraftManifestField;
        return err;
    };
    try validateManifest(&value);
    return .{
        .value = value,
        .source = try arena.allocator().dupe(u8, source),
        .arena = arena,
    };
}

fn isDraftField(token: []const u8) bool {
    const name = std.mem.trimStart(u8, token, ".");
    for (draft_fields) |field| if (std.mem.eql(u8, name, field)) return true;
    return false;
}

pub fn parseLedger(
    allocator: std.mem.Allocator,
    source: [:0]const u8,
    meta: *ziggy.Deserializer.Meta,
) LedgerError!LoadedLedger {
    if (source_manager.invalidUtf8Offset(source) != null) return error.InvalidUtf8;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const value = try ziggy.deserializeLeaky(
        Ledger,
        arena.allocator(),
        try maskBom(arena.allocator(), source),
        meta,
        .{ .copy_strings = .always },
    );
    try validateLedger(&value);
    return .{
        .value = value,
        .source = try arena.allocator().dupe(u8, source),
        .arena = arena,
    };
}

pub fn validateLedger(ledger: *const Ledger) LedgerValidationError!void {
    if (ledger.format_version != 1) return error.UnsupportedLedgerFormat;
    for (ledger.revisions, 0..) |entry, index| {
        if (!validId(entry)) return error.InvalidLedgerEntry;
        if (firstIndex(ledger.revisions[0..index], entry) != null)
            return error.DuplicateLedgerEntry;
    }
}

/// A copy of a Ziggy source with its byte order mark replaced by spaces, so
/// the deserializer sees plain whitespace and every offset it reports is an
/// offset into the original file.
pub fn maskBom(allocator: std.mem.Allocator, source: [:0]const u8) std.mem.Allocator.Error![:0]u8 {
    const copy = try allocator.dupeSentinel(u8, source, 0);
    @memset(copy[0..source_manager.bomLength(copy)], ' ');
    return copy;
}

pub fn validateManifest(manifest: *const Manifest) ManifestValidationError!void {
    if (manifest.format_version != 1) return error.UnsupportedFormatVersion;
    if (!validId(manifest.revision)) return error.InvalidRevisionId;
    if (manifest.description.len == 0) return error.EmptyDescription;
    if (!validUtcTimestamp(manifest.created_utc)) return error.InvalidCreatedUtc;

    if (manifest.backends.len == 0) return error.MissingBackend;
    var sqlite = false;
    var postgres = false;
    for (manifest.backends) |backend| switch (backend) {
        .sqlite => {
            if (sqlite) return error.DuplicateBackend;
            sqlite = true;
        },
        .postgres => {
            if (postgres) return error.DuplicateBackend;
            postgres = true;
        },
    };
    if (sqlite) {
        const policy = manifest.transaction.sqlite orelse
            return error.MissingTransactionPolicy;
        if (policy != .always) return error.UnsupportedSqliteTransaction;
    } else if (manifest.transaction.sqlite != null) {
        return error.UnexpectedTransactionPolicy;
    }
    if (postgres) {
        _ = manifest.transaction.postgres orelse
            return error.MissingTransactionPolicy;
    } else if (manifest.transaction.postgres != null) {
        return error.UnexpectedTransactionPolicy;
    }
}

/// Discovers the revisions in the migration root `root`, reading every file
/// through `project_inputs` so the project's path and size limits apply.
pub fn discover(
    allocator: std.mem.Allocator,
    project_inputs: *inputs.Inputs,
    root: std.Io.Dir,
) anyerror!Discovery {
    return discoverImpl(allocator, project_inputs, root, null);
}

pub fn discoverWithDiagnostics(
    allocator: std.mem.Allocator,
    project_inputs: *inputs.Inputs,
    root: std.Io.Dir,
    diagnostic_list: *diagnostics.List,
) anyerror!Discovery {
    return discoverImpl(allocator, project_inputs, root, diagnostic_list);
}

fn discoverImpl(
    allocator: std.mem.Allocator,
    project_inputs: *inputs.Inputs,
    root: std.Io.Dir,
    diagnostic_list: ?*diagnostics.List,
) anyerror!Discovery {
    const diagnostics_before = if (diagnostic_list) |list| list.slice().len else 0;
    var directory_names = try revisionDirectories(allocator, project_inputs, root);
    defer {
        for (directory_names.items) |name| allocator.free(name);
        directory_names.deinit(allocator);
    }

    var loaded: std.ArrayList(DiscoveredRevision) = .empty;
    defer {
        for (loaded.items) |*revision| revision.deinit();
        loaded.deinit(allocator);
    }
    for (directory_names.items) |directory_name| {
        const revision = try loadRevision(allocator, project_inputs, root, directory_name, diagnostic_list) orelse
            continue;
        try loaded.append(allocator, revision);
    }

    var ledger = try loadLedger(allocator, project_inputs, root, diagnostic_list) orelse
        return emptyDiscovery(allocator);
    defer ledger.deinit();

    // A revision that failed to load would also surface as a ledger mismatch,
    // so ledger matching runs only over a fully loaded set.
    if (diagnostic_list) |list| if (list.slice().len != diagnostics_before) return emptyDiscovery(allocator);

    const order = try allocator.alloc(?usize, ledger.value.revisions.len);
    defer allocator.free(order);
    if (!try matchLedger(&ledger, loaded.items, order, diagnostic_list))
        return emptyDiscovery(allocator);

    const revisions = try allocator.alloc(DiscoveredRevision, order.len);
    for (order, revisions) |index, *revision| {
        revision.* = loaded.items[index.?];
    }
    // Ownership moved into `revisions`; leave nothing behind for the deferred cleanup.
    loaded.clearRetainingCapacity();
    return .{ .allocator = allocator, .revisions = revisions };
}

fn emptyDiscovery(allocator: std.mem.Allocator) Discovery {
    return .{ .allocator = allocator, .revisions = &.{} };
}

fn revisionDirectories(
    allocator: std.mem.Allocator,
    project_inputs: *inputs.Inputs,
    root: std.Io.Dir,
) !std.ArrayList([]const u8) {
    const io = project_inputs.io;
    var directory_names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (directory_names.items) |name| allocator.free(name);
        directory_names.deinit(allocator);
    }
    var iterator = root.iterate();
    while (try iterator.next(io)) |entry| {
        // Only directories are revisions; the ledger and snapshots are read by name.
        const kind = try project_inputs.entryKind(root, entry.name, entry.kind, false);
        if (kind != .directory) continue;
        // Count before any manifest is read, so an oversized history fails
        // without buffering it.
        try project_inputs.countRevisions(root, directory_names.items.len + 1);
        try directory_names.append(allocator, try allocator.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, directory_names.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);
    return directory_names;
}

/// Loads one revision directory. With a diagnostic list, an invalid revision
/// is reported and skipped (null); without one, its error is returned.
fn loadRevision(
    allocator: std.mem.Allocator,
    project_inputs: *inputs.Inputs,
    root: std.Io.Dir,
    directory_name: []const u8,
    diagnostic_list: ?*diagnostics.List,
) !?DiscoveredRevision {
    const io = project_inputs.io;
    var directory = try root.openDir(io, directory_name, .{});
    defer directory.close(io);
    const raw_manifest = try project_inputs.readFile(allocator, directory, "revision.ziggy");
    defer allocator.free(raw_manifest);
    const manifest_source = try allocator.dupeSentinel(u8, raw_manifest, 0);
    defer allocator.free(manifest_source);
    var meta: ziggy.Deserializer.Meta = .init;
    var loaded = parseManifest(allocator, manifest_source, &meta) catch |err| {
        const list = diagnostic_list orelse return err;
        try appendManifestDiagnostic(list, directory_name, manifest_source, &meta, err);
        return null;
    };
    errdefer loaded.deinit();
    if (directory_name.len < 13 or directory_name[12] != '_' or
        !std.mem.eql(u8, directory_name[0..12], loaded.manifest().revision))
    {
        return revisionFailure(error.DirectoryRevisionMismatch, &loaded, diagnostic_list, directory_name, manifest_source);
    }
    for (draft_sql_files) |name| {
        directory.access(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        return revisionFailure(error.DraftSqlFile, &loaded, diagnostic_list, directory_name, manifest_source);
    }

    const common_sql = try project_inputs.readOptional(allocator, directory, "common.sql");
    errdefer allocator.free(common_sql);
    const sqlite_sql = try project_inputs.readOptional(allocator, directory, "sqlite.sql");
    errdefer allocator.free(sqlite_sql);
    const postgres_sql = try project_inputs.readOptional(allocator, directory, "postgres.sql");
    errdefer allocator.free(postgres_sql);

    validateSqlFiles(loaded.manifest(), common_sql, sqlite_sql, postgres_sql) catch |err| {
        const list = diagnostic_list orelse return err;
        try appendRevisionDiagnostic(list, directory_name, manifest_source, err);
        allocator.free(common_sql);
        allocator.free(sqlite_sql);
        allocator.free(postgres_sql);
        loaded.deinit();
        return null;
    };

    return .{
        .allocator = allocator,
        .directory = try allocator.dupe(u8, directory_name),
        .manifest_path = try manifestPath(allocator, directory_name),
        .manifest = loaded,
        .common_sql = common_sql,
        .sqlite_sql = sqlite_sql,
        .postgres_sql = postgres_sql,
    };
}

fn revisionFailure(
    err: DiscoveryError,
    loaded: *LoadedManifest,
    diagnostic_list: ?*diagnostics.List,
    directory_name: []const u8,
    manifest_source: []const u8,
) !?DiscoveredRevision {
    const list = diagnostic_list orelse return err;
    try appendRevisionDiagnostic(list, directory_name, manifest_source, err);
    loaded.deinit();
    return null;
}

/// Reads and validates the ledger. With a diagnostic list, a missing or
/// invalid ledger is reported (null); without one, its error is returned.
fn loadLedger(
    allocator: std.mem.Allocator,
    project_inputs: *inputs.Inputs,
    root: std.Io.Dir,
    diagnostic_list: ?*diagnostics.List,
) !?LoadedLedger {
    root.access(project_inputs.io, ledger_file, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => {
            const list = diagnostic_list orelse return error.MissingLedger;
            try list.appendDiagnostic(.{
                .severity = .err,
                .code = "M035",
                .message = "migration root has no `history.ziggy` ledger",
                .help = "create `history.ziggy` with `.format_version = 1` and `.revisions` listing every revision ID in order",
            });
            return null;
        },
        else => return err,
    };
    const raw = try project_inputs.readFile(allocator, root, ledger_file);
    defer allocator.free(raw);
    const source = try allocator.dupeSentinel(u8, raw, 0);
    defer allocator.free(source);
    var meta: ziggy.Deserializer.Meta = .init;
    return parseLedger(allocator, source, &meta) catch |err| {
        const list = diagnostic_list orelse return err;
        try appendLedgerDiagnostic(list, source, &meta, err);
        return null;
    };
}

/// Resolves every ledger entry to a loaded revision, writing the index of each
/// into `order`. Returns false when the ledger and directories disagree.
fn matchLedger(
    ledger: *const LoadedLedger,
    loaded: []const DiscoveredRevision,
    order: []?usize,
    diagnostic_list: ?*diagnostics.List,
) !bool {
    std.debug.assert(order.len == ledger.value.revisions.len);
    var matched = true;
    for (loaded, 0..) |*revision, index| {
        const first = firstRevision(loaded[0..index], revision.id()) orelse continue;
        matched = false;
        const list = diagnostic_list orelse return error.DuplicateRevision;
        const labels = [_]diagnostics.Label{
            .{ .span = revisionFieldSpan(&loaded[first], "revision"), .message = "first definition" },
            .{ .span = revisionFieldSpan(revision, "revision"), .message = "duplicate definition", .primary = true },
        };
        try list.appendDiagnostic(.{
            .severity = .err,
            .code = "M031",
            .message = "migration revision ID is defined more than once",
            .primary = labels[1].span,
            .labels = &labels,
            .help = "assign a new unique 12-character revision ID",
        });
    }
    if (!matched) return false;

    if (ledger.value.revisions.len == 0 and loaded.len == 0) {
        const list = diagnostic_list orelse return error.EmptyLedger;
        try list.appendDiagnostic(.{
            .severity = .err,
            .code = "M030",
            .message = "migration ledger has no revisions",
            .primary = ledgerFieldSpan(ledger.source, "revisions"),
            .help = "create an initial revision and list its ID in `.revisions`",
        });
        return false;
    }

    for (ledger.value.revisions, order) |entry, *slot| {
        slot.* = firstRevision(loaded, entry);
        if (slot.* != null) continue;
        matched = false;
        const list = diagnostic_list orelse return error.LedgerEntryWithoutRevision;
        const note = try std.fmt.allocPrint(list.arena.allocator(), "no directory named `{s}_*`", .{entry});
        try list.appendDiagnostic(.{
            .severity = .err,
            .code = "M038",
            .message = "ledger lists a revision that has no directory",
            .primary = ledgerEntrySpan(ledger.source, entry),
            .notes = &.{note},
            .help = "restore the revision directory or remove the entry from `.revisions`",
        });
    }
    for (loaded) |*revision| {
        if (firstIndex(ledger.value.revisions, revision.id()) != null) continue;
        matched = false;
        const list = diagnostic_list orelse return error.UnlistedRevision;
        const labels = [_]diagnostics.Label{
            .{ .span = revisionFieldSpan(revision, "revision"), .message = "revision directory", .primary = true },
            .{ .span = ledgerFieldSpan(ledger.source, "revisions"), .message = "missing from the ledger" },
        };
        try list.appendDiagnostic(.{
            .severity = .err,
            .code = "M039",
            .message = "revision is not listed in the ledger",
            .primary = labels[0].span,
            .labels = &labels,
            .help = "append the revision ID to the end of `.revisions` in `history.ziggy`",
        });
    }
    return matched;
}

fn firstRevision(revisions: []const DiscoveredRevision, revision_id: []const u8) ?usize {
    for (revisions, 0..) |*revision, index| {
        if (std.mem.eql(u8, revision.id(), revision_id)) return index;
    }
    return null;
}

fn firstIndex(values: []const []const u8, value: []const u8) ?usize {
    for (values, 0..) |candidate, index| {
        if (std.mem.eql(u8, candidate, value)) return index;
    }
    return null;
}

fn appendManifestDiagnostic(
    list: *diagnostics.List,
    directory: []const u8,
    source: [:0]const u8,
    meta: *const ziggy.Deserializer.Meta,
    err: anyerror,
) !void {
    const path = try manifestPath(list.arena.allocator(), directory);
    const field = manifestErrorField(err);
    const span = if (field) |name|
        fieldSpan(path, source, name)
    else if (isZiggyError(err) or err == error.DraftManifestField)
        diagnostics.spanAt(path, source, meta.error_loc.start, meta.error_loc.end)
    else
        fieldSpan(path, source, "format_version");
    try list.appendDiagnostic(.{
        .severity = .err,
        .code = manifestErrorCode(err),
        .message = manifestErrorMessage(err),
        .primary = span,
        .notes = &.{@errorName(err)},
        .help = manifestErrorHelp(err),
    });
}

fn appendLedgerDiagnostic(
    list: *diagnostics.List,
    source: [:0]const u8,
    meta: *const ziggy.Deserializer.Meta,
    err: anyerror,
) !void {
    const span = switch (err) {
        error.UnsupportedLedgerFormat => ledgerFieldSpan(source, "format_version"),
        error.InvalidLedgerEntry, error.DuplicateLedgerEntry => ledgerFieldSpan(source, "revisions"),
        else => if (isZiggyError(err))
            diagnostics.spanAt(ledger_file, source, meta.error_loc.start, meta.error_loc.end)
        else
            ledgerFieldSpan(source, "format_version"),
    };
    const code: []const u8 = if (err == error.DuplicateLedgerEntry) "M037" else "M036";
    const message: []const u8 = switch (err) {
        error.UnsupportedLedgerFormat => "unsupported migration ledger format",
        error.InvalidLedgerEntry => "ledger entry must be a 12-character lowercase hexadecimal revision ID",
        error.DuplicateLedgerEntry => "ledger lists the same revision more than once",
        else => "migration ledger is invalid",
    };
    const help: ?[]const u8 = switch (err) {
        error.UnsupportedLedgerFormat => "use `.format_version = 1`",
        error.DuplicateLedgerEntry => "keep each revision ID once, at its position in application order",
        else => "`history.ziggy` holds `.format_version = 1` and `.revisions = [\"<id>\", ...]`",
    };
    try list.appendDiagnostic(.{
        .severity = .err,
        .code = code,
        .message = message,
        .primary = span,
        .notes = &.{@errorName(err)},
        .help = help,
    });
}

fn appendFieldDiagnostic(
    list: *diagnostics.List,
    directory: []const u8,
    source: []const u8,
    field: []const u8,
    code: []const u8,
    message: []const u8,
    help: ?[]const u8,
) !void {
    const path = try manifestPath(list.arena.allocator(), directory);
    try list.appendDiagnostic(.{
        .severity = .err,
        .code = code,
        .message = message,
        .primary = fieldSpan(path, source, field),
        .help = help,
    });
}

fn appendRevisionDiagnostic(
    list: *diagnostics.List,
    directory: []const u8,
    source: []const u8,
    err: DiscoveryError,
) !void {
    const field: []const u8 = switch (err) {
        error.DirectoryRevisionMismatch => "revision",
        else => "backends",
    };
    const code: []const u8 = switch (err) {
        error.DirectoryRevisionMismatch => "M010",
        error.MissingUpgradeSql => "M020",
        error.DraftSqlFile => "M021",
        error.UnexpectedBackendSql => "M022",
        else => unreachable,
    };
    const message: []const u8 = switch (err) {
        error.DirectoryRevisionMismatch => "revision ID does not match its directory prefix",
        error.MissingUpgradeSql => "revision has no effective SQL",
        error.DraftSqlFile => "revision contains a `.up.sql` or `.down.sql` file",
        error.UnexpectedBackendSql => "revision contains SQL for a backend it does not target",
        else => unreachable,
    };
    const help: []const u8 = switch (err) {
        error.DirectoryRevisionMismatch => "rename the directory or correct `.revision` so their 12-character IDs match",
        error.MissingUpgradeSql => "add `common.sql` or a backend-specific `<backend>.sql`",
        error.DraftSqlFile => "rename `*.up.sql` to `*.sql` and delete `*.down.sql`; migrations are forward-only",
        error.UnexpectedBackendSql => "remove the backend SQL file or add that backend to `.backends` with a transaction policy",
        else => unreachable,
    };
    try appendFieldDiagnostic(list, directory, source, field, code, message, help);
}

fn revisionFieldSpan(revision: *const DiscoveredRevision, field: []const u8) diagnostics.Span {
    return fieldSpan(revision.manifest_path, revision.manifest.source, field);
}

fn ledgerFieldSpan(source: []const u8, field: []const u8) diagnostics.Span {
    return fieldSpan(ledger_file, source, field);
}

/// The span of the quoted ledger entry `entry`, or of `.revisions` when absent.
fn ledgerEntrySpan(source: []const u8, entry: []const u8) diagnostics.Span {
    var pattern_buffer: [16]u8 = undefined;
    const pattern = std.fmt.bufPrint(&pattern_buffer, "\"{s}\"", .{entry}) catch
        return ledgerFieldSpan(source, "revisions");
    const start = std.mem.indexOf(u8, source, pattern) orelse
        return ledgerFieldSpan(source, "revisions");
    return diagnostics.spanAt(ledger_file, source, start, start + pattern.len);
}

fn manifestPath(allocator: std.mem.Allocator, directory: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}/revision.ziggy", .{directory});
}

fn fieldSpan(path: []const u8, source: []const u8, field: []const u8) diagnostics.Span {
    var pattern_buffer: [64]u8 = undefined;
    const pattern = std.fmt.bufPrint(&pattern_buffer, ".{s}", .{field}) catch field;
    const start = std.mem.indexOf(u8, source, pattern) orelse 0;
    const equals = std.mem.indexOfScalarPos(u8, source, start, '=') orelse start;
    var value_start = @min(equals + 1, source.len);
    while (value_start < source.len and std.ascii.isWhitespace(source[value_start])) : (value_start += 1) {}
    var end = value_start;
    while (end < source.len and source[end] != '\n' and source[end] != ',') : (end += 1) {}
    if (end == value_start) end = @min(value_start + 1, source.len);
    return diagnostics.spanAt(path, source, value_start, end);
}

fn manifestErrorField(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.UnsupportedFormatVersion => "format_version",
        error.InvalidRevisionId => "revision",
        error.EmptyDescription => "description",
        error.InvalidCreatedUtc => "created_utc",
        error.MissingBackend, error.DuplicateBackend => "backends",
        error.MissingTransactionPolicy, error.UnexpectedTransactionPolicy, error.UnsupportedSqliteTransaction => "transaction",
        else => null,
    };
}

fn manifestErrorCode(err: anyerror) []const u8 {
    return switch (err) {
        error.UnsupportedFormatVersion => "M001",
        error.InvalidRevisionId => "M002",
        error.EmptyDescription => "M006",
        error.InvalidCreatedUtc => "M007",
        error.MissingBackend, error.DuplicateBackend => "M008",
        error.MissingTransactionPolicy, error.UnexpectedTransactionPolicy, error.UnsupportedSqliteTransaction => "M009",
        error.DraftManifestField => "M011",
        else => "M000",
    };
}

fn manifestErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.UnsupportedFormatVersion => "unsupported migration manifest format",
        error.InvalidRevisionId => "revision ID must be 12 lowercase hexadecimal characters",
        error.EmptyDescription => "revision description cannot be empty",
        error.InvalidCreatedUtc => "revision timestamp must use canonical UTC form",
        error.MissingBackend => "revision must target at least one backend",
        error.DuplicateBackend => "revision backend is listed more than once",
        error.MissingTransactionPolicy => "targeted backend is missing a transaction policy",
        error.UnexpectedTransactionPolicy => "untargeted backend has a transaction policy",
        error.UnsupportedSqliteTransaction => "SQLite revisions must use transaction policy `always`",
        error.DraftManifestField => "migration manifest uses a removed draft field",
        error.UnknownField => "migration manifest contains an unknown field",
        error.DuplicateField => "migration manifest contains a duplicate field",
        error.MissingField => "migration manifest is missing a required field",
        error.Unexpected => "migration manifest contains an unexpected token",
        error.Overflow => "migration manifest integer is out of range",
        else => "migration manifest is invalid",
    };
}

fn manifestErrorHelp(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.UnsupportedFormatVersion => "use a supported manifest format version",
        error.InvalidRevisionId => "generate a new 12-character lowercase hexadecimal revision ID",
        error.MissingBackend, error.DuplicateBackend => "list each targeted backend exactly once",
        error.MissingTransactionPolicy, error.UnexpectedTransactionPolicy, error.UnsupportedSqliteTransaction => "make `.transaction` match `.backends`",
        error.DraftManifestField => "remove `.parents` and `.reversible`; order comes from `history.ziggy` and migrations are forward-only",
        else => null,
    };
}

fn isZiggyError(err: anyerror) bool {
    return switch (err) {
        error.Unexpected, error.Overflow, error.DuplicateField, error.UnknownField, error.MissingField => true,
        else => false,
    };
}

pub fn targetsBackend(manifest: *const Manifest, backend: Backend) bool {
    for (manifest.backends) |candidate| if (candidate == backend) return true;
    return false;
}

fn validateSqlFiles(
    manifest: *const Manifest,
    common_sql: []const u8,
    sqlite_sql: []const u8,
    postgres_sql: []const u8,
) DiscoveryError!void {
    const common_present = hasSql(common_sql);
    const sqlite_present = hasSql(sqlite_sql);
    const postgres_present = hasSql(postgres_sql);

    if (!targetsBackend(manifest, .sqlite) and sqlite_present) return error.UnexpectedBackendSql;
    if (!targetsBackend(manifest, .postgres) and postgres_present) return error.UnexpectedBackendSql;

    for (manifest.backends) |backend| {
        const backend_present = switch (backend) {
            .sqlite => sqlite_present,
            .postgres => postgres_present,
        };
        if (!common_present and !backend_present) return error.MissingUpgradeSql;
    }
}

fn hasSql(source: []const u8) bool {
    return std.mem.trim(u8, source, &std.ascii.whitespace).len != 0;
}

pub fn validId(value: []const u8) bool {
    if (value.len != 12) return false;
    for (value) |c| {
        if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    }
    return true;
}

fn validUtcTimestamp(value: []const u8) bool {
    if (value.len != 20 or value[4] != '-' or value[7] != '-' or
        value[10] != 'T' or value[13] != ':' or value[16] != ':' or
        value[19] != 'Z') return false;
    for (value, 0..) |c, index| switch (index) {
        4, 7, 10, 13, 16, 19 => {},
        else => if (!std.ascii.isDigit(c)) return false,
    };
    return true;
}
