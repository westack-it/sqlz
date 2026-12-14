# Migrations

sqlz migrations are forward-only and totally ordered. SQLite and PostgreSQL share one
ordered history. A revision has an opaque ID and optional backend-specific SQL. The
ledger `migrations/history.ziggy` defines the order; parents, timestamps, and
directory names do not. sqlz has no downgrades. A committed, generated schema
snapshot per backend makes the database layout at any commit readable from git
alone. Schema diffing and autogeneration are outside 0.1. See
[ADR 0044](adr/0044-forward-only-linear-migrations-and-schema-snapshots.md).

## Files

```text
migrations/
  history.ziggy
  schema.sqlite.sql
  schema.postgres.sql
  a1b2c3d4e5f6_create_users/
    revision.ziggy
    common.sql
    sqlite.sql
    postgres.sql
```

IDs are 12 random lowercase hexadecimal characters. The directory prefix must
match the manifest. A format-1 manifest is:

```ziggy
.format_version = 1,
.revision = "a1b2c3d4e5f6",
.description = "create users",
.created_utc = "2026-09-03T12:00:00Z",
.backends = [.sqlite, .postgres],
.transaction = .{ .sqlite = .always, .postgres = .always },
```

Unknown fields are errors. `created_utc` is informational and never affects order.
Backend entries are unique and canonical. Every targeted backend needs non-empty
effective SQL. `transaction` has one policy per targeted backend: `always` or
`never`. SQLite supports only `always` in 0.1. PostgreSQL `never` permits reviewed
operations such as `CREATE INDEX CONCURRENTLY` and leaves boundary control to the
runner. Empty revisions are rejected.

No sqlz release has shipped. Format 1 therefore means this shape. The earlier
draft fields `parents` and `reversible` (`M011`) and `*.up.sql`/`*.down.sql` files
(`M021`) are rejected with a diagnostic that names the replacement.

## Ledger

`migrations/history.ziggy` lists every revision in application order:

```ziggy
.format_version = 1,
.revisions = [
  "a1b2c3d4e5f6",
  "b7c8d9e0f1a2",
],
```

The last entry is the head. Validation requires every revision directory to appear
exactly once in the ledger and every ledger entry to name an existing directory.
A missing ledger (`M035`), an invalid one (`M036`), duplicate entries (`M037`),
entries without a directory (`M038`), and directories missing from the ledger
(`M039`) are diagnostics that label the ledger entry and the manifest.

A new revision is appended to the end of the list. Two branches that each add a
revision edit the same lines, so git reports a merge conflict. The author of the
later branch resolves it by putting their entry last and regenerating the
snapshots. Their revision directory does not need to be renamed. A revision is
immutable after it is merged into the default branch; applied-state checksums
enforce this for every database it reached.

## Effective SQL

A revision runs `common.sql` and then `<backend>.sql`. Common files apply only to
listed backends. Files may interleave DDL and DML. They must not contain
transaction-control statements because the runner owns transaction boundaries.
Query annotations and named parameters are invalid in migration SQL. Unsupported
schema operations require a reviewed opaque catalog directive and reduce the
associated proof as documented by the checker.

## Schema snapshots

Each backend in the project's checking profiles has a committed snapshot,
`migrations/schema.<backend>.sql`. Its content is the catalog produced by offline
replay of the whole ledger, printed as canonical DDL:

- A header comment names the format version, the backend, and the head revision ID.
  It states that the file is generated.
- Objects are printed in a deterministic order: schemas, enum types, domains,
  tables, and indexes, each group sorted by qualified name; then, for PostgreSQL,
  foreign keys as `ALTER TABLE ... ADD FOREIGN KEY` so every referenced table and
  index exists first; then views in creation order, since a view may select from
  an earlier one. SQLite cannot add a reference to an existing table, so its
  foreign keys stay inline in `CREATE TABLE`.
- Formatting is canonical, so a schema change appears as a minimal text diff.
  Identifiers are quoted only when they need it. Expressions (defaults, checks,
  generated columns, index predicates) are kept as written in the migration with
  comments dropped and whitespace normalized.
- A table prints column types with modifiers such as `varchar(255)`, defaults,
  identity and generated columns, nullability, primary keys, single- and
  multi-column UNIQUE constraints, CHECK constraints, and foreign keys with their
  `ON DELETE`/`ON UPDATE` actions. Indexes print their access method and partial
  predicate. A view prints its `CREATE VIEW` statement as written.
- Replay keeps these facts through `ALTER TABLE` (add and drop constraints, set
  and drop defaults, drop columns) and renames: references follow renamed tables
  and columns, and column names inside CHECK expressions and index predicates are
  rewritten. A dropped column takes its constraints with it. Unnamed constraints
  are matched by the names PostgreSQL chooses (`<table>_<columns>_fkey`, `_key`,
  `_check`, `_pkey`).
- Not modelled: foreign key match types and deferrability, `NO INHERIT`,
  expression indexes, collations, and sequences outside identity columns.
- Objects known only through opaque catalog directives appear as marked comments,
  not DDL. A snapshot that contains such markers is not executable.

Migrations remain the source of truth; the snapshot is a verified projection. Code
generation and `zig build sqlz -- check` fail with `M040` when a snapshot is
missing or differs from replay, pointing at the first differing line. The diagnostic's help text names
`zig build sqlz -- schema write`, which regenerates the snapshots. The build never
writes into the source tree.

Executing a snapshot without opaque markers against an empty database must produce
a catalog equivalent to replay. Tests enforce this for both backends. The snapshot
contains schema only; DML effects of migrations are not represented.

The database layout at any commit is
`git show <commit>:migrations/schema.<backend>.sql`. Its history is
`git log -p migrations/schema.<backend>.sql`. Pull requests show every schema change
as a snapshot diff next to the migration SQL that caused it.

## Query checking

Query checking targets the ledger head. Checking against an earlier ledger position,
for rolling deployments, is deferred.

## Planning and execution

Targets are `head`, a full or unambiguous ID prefix, and `+N`. A database is at
ledger position *k* when its applied revisions are exactly the first *k* ledger
entries, in order, with matching checksums. The plan is the ledger slice from *k*
to the target. Every plan is validated in full before any mutation. There are no
downgrade plans.

The runner acquires a project-scoped backend lock with a configurable 30-second
default timeout and never falls back to unlocked execution. PostgreSQL uses an
advisory lock and wraps `always` revisions in a transaction. SQLite uses an
immediate write transaction and busy timeout. A `never` revision is journaled
statement by statement. Backend operations that cannot satisfy the declared
policy are rejected during preflight.

A failed `always` revision rolls back and leaves the database at the previous
position. Because the failed revision was never recorded as applied, its author may
fix it and run the upgrade again. A revision that was applied and is wrong is
corrected by a new forward revision, or by restoring a backup.

## State, repair, and runtime use

Project UUID, semantic fingerprint, checksums, applied revisions, and command/step
journal semantics are normative in [migration-state.md](migration-state.md).
Mismatched identity, edited applied files, unknown revisions, and an applied set
that is not a ledger prefix fail closed. Repair and rebind are explicit confirmed
actions. `state stamp TARGET` records the ledger slice from the current position
through TARGET as applied without executing SQL. It keeps the prefix invariant: it
never stamps a non-contiguous set, and it refuses a TARGET at or before the current
position.

A developer database that applied a branch revision which later moved during a
rebase is no longer a ledger prefix. sqlz reports the first diverging position, and
the developer resets that database.

The host command is `zig build sqlz -- ...`, documented in [cli.md](cli.md). The
runtime migration module embeds the same validated ledger and exposes plan, status,
and upgrade operations over a sqlz connection. It uses identical locks, state
upgrades, checksums, journaling, and structured Results. It does not shell out or
read source files at runtime.

## Baselines and history compaction (0.2)

Long histories can be compacted with a baseline. This is deferred to 0.2 and
replaces the checkpoint design of ADR 0036.

- A baseline revision states the ledger position it covers, `through`. Its SQL
  creates the schema at that position, normally generated from the snapshot at
  `through`. It may also contain reviewed seed DML.
- Verification replays the ledger through `through` and the baseline separately for
  each backend and requires equivalent catalogs. Equality with the committed
  snapshot at `through` is the same proof in text form. DML equivalence is not
  provable; review output lists DML-bearing baseline files.
- An empty database runs the baseline and continues after `through`. State records
  baseline evidence, not fabricated applied rows. A database that already has
  applied history never runs the baseline and continues along the ledger.
- After every deployment is known to be at or beyond `through`, the revision
  directories through `through` may be deleted in a separate commit. Their ledger
  entries stay as tombstones with their checksums, so databases at or beyond the
  boundary remain verifiable and the IDs stay reserved. A database below a pruned
  boundary fails with a diagnostic that names the missing revisions. Its operators
  run an older release that still has them.
- Only one baseline is active at a time. A later baseline covers a later position
  and is verified against the earlier baseline plus the live suffix.

The baseline manifest and ledger tombstone formats will be specified together with
the 0.2 implementation.

## Tests

Fixtures cover linear histories, backend no-op revisions, ledger duplicates and
missing or unlisted entries, rejected draft fields, checksum drift, non-prefix
applied state, identity mismatch, lock contention and timeouts, interrupted journal
steps, automatic state upgrades, and equivalent CLI and runtime planning on both
engines. Snapshot fixtures cover stale snapshots, deterministic output, opaque
markers, and snapshot-replay catalog equivalence on both backends.
