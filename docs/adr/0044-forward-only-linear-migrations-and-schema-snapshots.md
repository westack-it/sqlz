# ADR 0044: Forward-only linear migrations and schema snapshots

- Status: Accepted
- Date: 2026-12-14

## Context

ADRs 0021 and 0022 chose an Alembic-style revision DAG with per-revision downgrade
SQL, merge revisions, and merge-path schema convergence. ADR 0036 proposed
checkpoint compaction on top of that graph. Together they require parent sets,
multiple heads, merge validation, downgrade planning and checking, irreversible
preflight, and a checkpoint coexistence/adoption/finalization lifecycle.

The project does not need downgrades. Its most important migration requirement is
that the database layout at any commit can be reconstructed from git alone.

A partial order works against that requirement. Two databases at the same set of
heads may have applied branch revisions in different orders. The checker can prove
catalog convergence at a merge but not DML convergence, so "the layout at commit X"
is only well defined for the catalog and only through sqlz replay.

Other tools were surveyed in December 2026:

- Cloudflare D1, Flyway, sqlx, and golang-migrate use linear, forward-only,
  numbered or timestamped files and an applied table. Parallel branches can create
  colliding numbers without a git conflict.
- Supabase uses linear timestamped SQL migrations and optionally declarative schema
  files from which migrations are generated.
- Prisma treats a declarative schema as the source of truth, generates linear
  checksummed migrations by replaying history into a shadow database, and has no
  generated down migrations.
- Atlas keeps linear versioned migrations plus an `atlas.sum` integrity file. Two
  branches that both add a migration conflict on that file in git, so the second
  branch must rebase before it merges.

## Decision

Migrations are forward-only and totally ordered.

1. **Ordered ledger.** `migrations/history.ziggy` lists every revision ID in
   application order. Order comes only from this ledger, not from parents,
   timestamps, or directory names. Two branches that each append a revision edit
   the same end of the list, so git reports a conflict and the second branch moves
   its entry to the end.
2. **Forward-only revisions.** A revision directory has a manifest and upgrade SQL
   only. Manifests have no `parents` or `reversible` fields, and there are no
   `.down.sql` files, downgrade commands, merge revisions, or multiple heads.
3. **Committed schema snapshots.** Each checked backend has a generated canonical
   schema file, `migrations/schema.<backend>.sql`, equal to offline replay of the
   whole ledger. Code generation fails when a snapshot is stale, and
   `zig build sqlz -- schema write` regenerates it. The layout at any commit is
   `git show <commit>:migrations/schema.<backend>.sql`, and `git log -p` on that
   file is the schema's history.
4. **Strict prefix state.** A database's applied revisions must be exactly a prefix
   of the ledger, with matching checksums. Anything else fails closed.
5. **Simpler compaction.** History compaction, still deferred to 0.2, becomes a
   baseline revision at a ledger position whose replay must equal the snapshot at
   that position. It replaces the ADR 0036 checkpoint lifecycle.

No sqlz release has shipped, so migration manifest format 1 is redefined rather
than versioned.

## Alternatives considered

- **Keep the DAG without downgrades.** Branch merges without renumbering are its
  only benefit, and the ledger conflict gives the same workflow more cheaply.
  Merge convergence, multiple heads, and order-dependent DML remain. Rejected.
- **Numbered or timestamped filenames as the order (D1, Flyway, Supabase).**
  Simple, but parallel branches merge silently with colliding or interleaved
  numbers, and a rebase renames directories. Rejected in favour of the ledger.
- **Single `parent` pointer per revision.** This forms a linked list and detects
  forks, but only at validation time, not as a git conflict. Rejected.
- **Declarative desired-state authoring (Prisma, Atlas, Supabase schemas).** This
  needs a reliable SQLite and PostgreSQL diff engine and still needs hand-written
  data migrations. Deferred. The committed snapshot keeps a later hybrid possible.
- **Reconstruction by replay only, without a snapshot.** Replay needs a sqlz build
  able to read old manifests and handle every old SQL construct. A committed
  snapshot needs only git and is reviewable in pull requests. Rejected as the only
  mechanism; replay remains the proof that the snapshot is correct.

## Consequences

- Removed from the design: downgrade SQL and checking, `migrate downgrade`, `base`,
  `heads` and `-N` targets, `revision merge`, merge convergence, irreversible
  preflight, and the checkpoint adoption and finalization lifecycle.
- Recovery from a bad applied migration is a new forward revision or a backup
  restore. Per-revision transactions still roll back a failed revision.
- A developer database that applied a revision which was later moved during a
  rebase no longer forms a ledger prefix and must be reset. Prisma and Atlas
  behave the same way.
- Authors update the ledger and snapshots for each new revision until
  `revision create` exists. Snapshot staleness is a build error with a fix command.
- sqlz needs a deterministic catalog-to-DDL printer for each backend. Snapshot
  output must replay to an equivalent catalog, and objects known only through
  opaque directives are marked in the snapshot instead of printed as DDL.
- The existing `src/migrations.zig` graph code, fixtures, and example must move to
  the new format.

## Normative references

- [Migrations](../migrations.md)
- [Migration state and journal](../migration-state.md)
- [SQL checker](../sql-checker.md)
- Supersedes [ADR 0021](0021-manual-revision-dag-and-migration-file-layout.md),
  [ADR 0022](0022-merge-convergence-and-head-only-query-checking.md), and
  [ADR 0036](0036-checkpoint-migrations-and-history-compaction.md).
